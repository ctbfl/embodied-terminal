// The GTK main thread owns one Python Pane per GhosttySurface. Load only
// installed resources and the system Python distribution, never the shell's
// working directory, user site or PYTHONPATH.
#define PY_SSIZE_T_CLEAN
#include <Python.h>
#include <pygobject.h>
#include <gio/gio.h>

GType embodied_document_get_type(void);

static PyObject *pane_type;

static void initialize(const char *resources) {
    g_type_ensure(embodied_document_get_type());
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.install_signal_handlers = 0;
    config.write_bytecode = 0;
    PyStatus status = PyConfig_SetString(&config, &config.program_name, L"/usr/bin/python3");
    if (!PyStatus_Exception(status))
        status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) Py_ExitStatusException(status);

    PyObject *gi = pygobject_init(3, 0, 0);
    PyObject *path = PyUnicode_DecodeFSDefault(resources);
    if (!gi || !path || PyList_Insert(PySys_GetObject("path"), 0, path) < 0)
        goto fail;
    Py_DECREF(path);
    Py_DECREF(gi);
    PyObject *module = PyImport_ImportModule("embodied.pane");
    if (!module) goto fail;
    pane_type = PyObject_GetAttrString(module, "Pane");
    Py_DECREF(module);
    if (!pane_type) goto fail;
    PyEval_SaveThread();
    return;
fail:
    PyErr_Print();
    g_error("Unable to initialize Embodied Terminal GTK features");
}

typedef int (*Automation)(GObject *, const char *, const char *, char **);
static Automation automate;

static PyObject *invoke(PyObject *unused, PyObject *args) {
    PyObject *widget;
    const char *operation, *value;
    if (!PyArg_ParseTuple(args, "O!ss", &PyGObject_Type, &widget, &operation, &value)) return NULL;
    GObject *object = pygobject_get(widget);
    if (!G_TYPE_CHECK_INSTANCE_TYPE(object, g_type_from_name("GhosttySurface"))) {
        PyErr_SetString(PyExc_TypeError, "Expected a terminal surface");
        return NULL;
    }
    g_autofree char *output = NULL;
    if (!automate(object, operation, value, &output)) {
        PyErr_SetString(PyExc_ValueError, output);
        return NULL;
    }
    return PyUnicode_FromString(output ? output : "");
}

static PyMethodDef invoke_method = {"invoke", invoke, METH_VARARGS, NULL};

PyObject *embodied_attach(const char *resources, GObject *surface, GObject *render,
                         GObject *title, GObject *machine, GObject *im, const char *directory,
                         const char *tty, Automation callback) {
    if (!pane_type) initialize(resources);
    PyGILState_STATE state = PyGILState_Ensure();
    if (callback) automate = callback;
    PyObject *pane = PyObject_CallFunction(pane_type, "NNNNNssN", pygobject_new(surface),
                                           pygobject_new(render), pygobject_new(title),
                                           pygobject_new(machine), pygobject_new(im), directory, tty,
                                           callback ? PyCFunction_New(&invoke_method, NULL) : Py_NewRef(Py_None));
    if (!pane) {
        PyErr_Print();
        g_error("Unable to attach Embodied Terminal GTK pane");
    }
    PyGILState_Release(state);
    return pane;
}

void embodied_detach(PyObject *pane) {
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *result = PyObject_CallMethod(pane, "close", NULL);
    if (!result) PyErr_Print();
    Py_XDECREF(result);
    Py_DECREF(pane);
    PyGILState_Release(state);
}

int embodied_event(PyObject *pane, const char *method, const char *text, double x, double y) {
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *result = PyObject_CallMethod(pane, method, "sdd", text, x, y);
    int handled = result ? PyObject_IsTrue(result) : -1;
    if (handled < 0) PyErr_Print();
    Py_XDECREF(result);
    PyGILState_Release(state);
    return handled != 0;
}

// Preserve file boundaries, including paths with embedded newlines, until
// the upload controller has decided whether to claim this drop.
int embodied_drop(PyObject *pane, GSList *list, GFile *single) {
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *files = PyList_New(single ? 1 : g_slist_length(list));
    if (single) PyList_SET_ITEM(files, 0, pygobject_new(G_OBJECT(single)));
    Py_ssize_t index = 0;
    for (; list; list = list->next) {
        PyObject *file = pygobject_new(G_OBJECT(list->data));
        PyList_SET_ITEM(files, index, file);
        index++;
    }
    PyObject *result = PyObject_CallMethod(pane, "drop", "N", files);
    int handled = result ? PyObject_IsTrue(result) : -1;
    if (handled < 0) PyErr_Print();
    Py_XDECREF(result);
    PyGILState_Release(state);
    return handled != 0;
}

int embodied_action(const char *name) {
    if (!pane_type) return 0;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *result = PyObject_CallMethod(pane_type, "dispatch", "s", name);
    int handled = result ? PyObject_IsTrue(result) : -1;
    if (handled < 0) PyErr_Print();
    Py_XDECREF(result);
    PyGILState_Release(state);
    return handled > 0;
}
