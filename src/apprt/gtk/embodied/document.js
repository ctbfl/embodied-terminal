// Only the bundled renderers run. Source text is never interpreted as JS.
for (const element of document.querySelectorAll(".math")) {
    const original = element.textContent
    const inline = original.startsWith("$") && !original.startsWith("$$")
    const n = inline ? 1 : 2
    try {
        katex.render(original.slice(n, -n), element, {
            displayMode: !inline || element.tagName === "MAIN",
            trust: false, maxExpand: 1000, maxSize: 20,
        })
    } catch (error) {
        if (!(error instanceof katex.ParseError)) throw error
        element.textContent = original
    }
}

let budget = 128 * 1024
let blocks = 32
for (const block of document.querySelectorAll("pre > code[class]")) {
    const language = block.className.slice("language-".length)
    const text = block.textContent
    const size = new TextEncoder().encode(text).length
    if (blocks && size <= Math.min(32768, budget) && hljs.getLanguage(language)) {
        block.innerHTML = hljs.highlight(text, {language, ignoreIllegals: true}).value
        budget -= size
        blocks--
    }
}

// Keep multi-line color spans while numbering logical source lines.
const source = document.querySelector("#source > code[class]")
if (source) {
    const lines = [document.createElement("span")]
    function walk(node) {
        if (node.nodeType === Node.TEXT_NODE) {
            const values = node.data.split("\n")
            for (let i = 0; i < values.length; i++) {
                if (i) lines.push(document.createElement("span"))
                const color = document.createElement("span")
                color.className = node.parentElement.className
                color.textContent = values[i]
                lines[lines.length - 1].append(color)
            }
        } else {
            node.childNodes.forEach(walk)
        }
    }
    walk(source)
    for (const line of lines) line.className = "line"
    const fragment = document.createDocumentFragment()
    for (const line of lines) fragment.append(line, "\n")
    source.replaceChildren(fragment)
    document.body.classList.toggle("lines", innerWidth > 520)
    addEventListener("resize", () => document.body.classList.toggle("lines", innerWidth > 520))
}
