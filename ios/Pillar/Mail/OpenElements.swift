/// The part of HTML's tree construction that decides how `TagScanner` reads what follows a tag (decision 0066): the
/// stack of open elements, with the namespace of each, so that `<style>` inside `<svg>` is markup and in HTML is
/// text, as WebKit's parser has it.
///
/// It follows the HTML standard's rules for foreign content: an SVG or MathML element on top; the HTML integration
/// points (SVG `<foreignObject>`, `<desc>` and `<title>`, MathML `<annotation-xml>` with an HTML encoding) and MathML
/// text integration points (`<mi>`, `<mo>`, `<mn>`, `<ms>`, `<mtext>`), where start tags are HTML's; the HTML tags
/// that break out of foreign content; self-closing foreign elements; and end tags in foreign content. Of the "in
/// body" rules it keeps those that pop elements: end tags by scope, by special element and by formatting element
/// (the adoption agency's effect on the stack), and the start tags that close an open `<p>`, `<li>`, `<dd>`, `<dt>`,
/// heading, `<option>`, `<button>`, `<a>`, `<nobr>`, or table cell, row or section. It leaves out what decides no
/// namespace, such as where an element goes in the tree, and the list of active formatting elements beyond the
/// stack; decision 0066 says what that misses.
///
/// Each query of the stack is answered from lists kept as elements are pushed and popped, so a tag costs constant
/// time, apart from pops, each of which undoes one push: the time is linear in the number of tags.
struct OpenElements {
    enum Namespace { case html, svg, math }

    enum Text {
        /// RAWTEXT or RCDATA: text to the element's own end tag.
        case rawText
        /// A `<script>`'s text, with its escapes.
        case scriptData
    }

    private struct Element {
        let name: String
        let namespace: Namespace
        /// Where start tags follow HTML's rules though the element is SVG or MathML.
        let isHTMLIntegrationPoint: Bool
        let isMathMLTextIntegrationPoint: Bool
        /// Taken out of the middle of the stack by a formatting element's end tag; it holds its place until popped.
        var isRemoved = false

        var isHTML: Bool { namespace == .html }
    }

    /// The elements, bottom first. `<html>` and `<body>` are implied below them, as index -1.
    private var stack: [Element] = []

    /// The indices of the elements of each kind, in order, so the nearest is the last.
    private struct Lists {
        var htmlByName: [String: [Int]] = [:]
        var foreignByName: [String: [Int]] = [:]
        var html: [Int] = []
        var special: [Int] = []
        /// The special elements but `<address>`, `<div>` and `<p>`, which `<li>`, `<dd>` and `<dt>` look past.
        var specialButAddressDivP: [Int] = []
        /// What bounds "in scope": HTML's boundaries, and the SVG and MathML integration points.
        var scope: [Int] = []
        /// `<ol>` and `<ul>`, which also bound list item scope.
        var lists: [Int] = []
        var buttons: [Int] = []
        /// `<table>` and `<template>`, which alone (with `<html>`) bound table scope.
        var tableScope: [Int] = []
        var headings: [Int] = []
    }

    private var lists = Lists()

    /// Whether the current node is an SVG or MathML element, where `<![CDATA[` starts a CDATA section.
    var isForeign: Bool { stack.last.map { !$0.isHTML } ?? false }

    private static let rawText: Set<String> = ["style", "xmp", "iframe", "noembed", "noframes", "textarea", "title"]
    private static let void: Set<String> = [
        "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "image", "img", "input", "keygen",
        "link", "meta", "param", "source", "track", "wbr",
    ]
    /// Start tags that leave the stack as it is.
    private static let ignoredStarts: Set<String> = ["html", "head", "body", "frameset"]
    /// HTML start tags that pop SVG and MathML elements back to HTML content (with `<font>` that has a `color`,
    /// `face` or `size`).
    private static let breakout: Set<String> = [
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed", "h1", "h2",
        "h3", "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta", "nobr", "ol", "p", "pre",
        "ruby", "s", "small", "span", "strong", "strike", "sub", "sup", "table", "tt", "u", "ul", "var",
    ]
    /// HTML's special elements, which stop an end tag that has no element of its own name above them.
    private static let special: Set<String> = [
        "address", "applet", "area", "article", "aside", "base", "basefont", "bgsound", "blockquote", "body", "br",
        "button", "caption", "center", "col", "colgroup", "dd", "details", "dir", "div", "dl", "dt", "embed",
        "fieldset", "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6",
        "head", "header", "hgroup", "hr", "html", "iframe", "img", "input", "keygen", "li", "link", "listing", "main",
        "marquee", "menu", "meta", "nav", "noembed", "noframes", "noscript", "object", "ol", "p", "param",
        "plaintext", "pre", "script", "search", "section", "select", "source", "style", "summary", "table", "tbody",
        "td", "template", "textarea", "tfoot", "th", "thead", "title", "tr", "track", "ul", "wbr", "xmp",
    ]
    /// The HTML elements that bound "in scope".
    private static let scopeBoundaries: Set<String> = [
        "applet", "caption", "html", "table", "td", "th", "marquee", "object", "template",
    ]
    private static let svgIntegrationPoints: Set<String> = ["foreignobject", "desc", "title"]
    private static let mathMLTextIntegrationPoints: Set<String> = ["mi", "mo", "mn", "ms", "mtext"]
    private static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    /// Start tags that close an open `<p>` first.
    private static let closesP: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl", "fieldset",
        "figcaption", "figure", "footer", "header", "hgroup", "main", "menu", "nav", "ol", "p", "search", "section",
        "summary", "ul", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "listing", "form", "hr", "xmp", "table",
        "plaintext", "li", "dd", "dt",
    ]
    /// End tags that pop to their element if it is in scope.
    private static let scoped: Set<String> = [
        "address", "article", "aside", "blockquote", "button", "center", "details", "dialog", "dir", "div", "dl",
        "fieldset", "figcaption", "figure", "footer", "header", "hgroup", "listing", "main", "menu", "nav", "ol",
        "pre", "search", "section", "summary", "ul", "form", "applet", "marquee", "object", "dd", "dt", "template",
        "select",
    ]
    /// End tags that pop to their element if it is in table scope.
    private static let tableScoped: Set<String> = [
        "table", "tbody", "tfoot", "thead", "tr", "td", "th", "caption", "colgroup",
    ]
    private static let formatting: Set<String> = [
        "a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u",
    ]
    private static let ignoredEnds: Set<String> = ["html", "head", "body", "br"]

    /// Takes in a tag, as the parser's tree construction does, and says if the tokenizer reads what follows it as
    /// text.
    mutating func process(_ tag: Tag) -> Text? {
        if tag.isEnd {
            processEnd(tag.name)
            return nil
        }
        guard let current = stack.last, !current.isHTML else { return processHTMLStart(tag) }
        // The start tags in foreign content that still follow HTML's rules.
        if current.isHTMLIntegrationPoint
            || (current.isMathMLTextIntegrationPoint && tag.name != "mglyph" && tag.name != "malignmark")
            || (current.namespace == .math && current.name == "annotation-xml" && tag.name == "svg") {
            return processHTMLStart(tag)
        }
        if Self.breakout.contains(tag.name)
            || (tag.name == "font" && ["color", "face", "size"].contains(where: { tag.value($0) != nil })) {
            popToHTMLContent()
            return processHTMLStart(tag)
        }
        if !tag.isSelfClosing { push(foreign: tag, in: current.namespace) }
        return nil
    }

    private mutating func processHTMLStart(_ tag: Tag) -> Text? {
        let name = tag.name
        switch name {
        case "svg", "math":
            if !tag.isSelfClosing { push(foreign: tag, in: name == "svg" ? .svg : .math) }
            return nil
        case "script":
            return .scriptData
        case _ where Self.rawText.contains(name):
            if name == "xmp" { closeP() }
            return .rawText
        case _ where Self.void.contains(name), _ where Self.ignoredStarts.contains(name):
            if name == "hr" { closeP() }
            return nil
        case "li":
            closeListItem(["li"])
        case "dd", "dt":
            closeListItem(["dd", "dt"])
        default:
            break
        }
        if Self.closesP.contains(name) { closeP() }
        switch name {
        case _ where Self.headings.contains(name):
            if let top = stack.last, top.isHTML, Self.headings.contains(top.name) { pop() }
        case "option", "optgroup":
            if let top = stack.last, top.isHTML, top.name == "option" { pop() }
        case "button":
            if let index = inScope(["button"]) { pop(to: index) }
        case "a", "nobr":
            endFormatting(name)
        case "td", "th":
            if let index = inTableScope(["td", "th"]) { pop(to: index) }
        case "tr":
            if let index = inTableScope(["tr"]) { pop(to: index) }
        case "tbody", "thead", "tfoot":
            if let index = inTableScope(["tbody", "thead", "tfoot"]) { pop(to: index) }
        default:
            break
        }
        push(Element(name: name, namespace: .html, isHTMLIntegrationPoint: false, isMathMLTextIntegrationPoint: false))
        return nil
    }

    private mutating func processEnd(_ name: String) {
        guard let current = stack.last, !current.isHTML else { return processHTMLEnd(name) }
        // Foreign content: `</br>` and `</p>` break out, as their start tags do.
        if name == "br" || name == "p" {
            popToHTMLContent()
            return processHTMLEnd(name)
        }
        // Otherwise the nearest SVG or MathML element of that name is popped, unless an HTML element comes first,
        // when HTML's rules take the tag.
        let foreign = lists.foreignByName[name]?.last ?? -1
        if foreign >= 0, foreign > (lists.html.last ?? -1) { return pop(to: foreign) }
        processHTMLEnd(name)
    }

    private mutating func processHTMLEnd(_ name: String) {
        if Self.ignoredEnds.contains(name) { return }
        var index: Int?
        if name == "p" {
            index = inScope(["p"], also: lists.buttons)
        } else if Self.headings.contains(name) {
            index = nearest(lists.headings, within: lists.scope)
        } else if name == "li" {
            index = inScope(["li"], also: lists.lists)
        } else if Self.tableScoped.contains(name) {
            index = inTableScope([name])
        } else if Self.scoped.contains(name) {
            index = inScope([name])
        } else if Self.formatting.contains(name) {
            return endFormatting(name)
        } else {
            // Any other end tag: the nearest HTML element of its name, unless a special element comes first.
            index = nearest(lists.htmlByName[name] ?? [], within: lists.special)
        }
        if let index { pop(to: index) }
    }

    /// A formatting element's end tag, as the adoption agency algorithm leaves the stack. With no special element
    /// above it, it is popped with everything above it. Otherwise its outer loop moves the element past each special
    /// element above it, up to 8 times, and pops what is above the last one when it gets there: so everything above
    /// the topmost special element goes, unless there are 8 or more. The element itself leaves the stack.
    private mutating func endFormatting(_ name: String) {
        guard let index = inScope([name]) else { return }
        // The special elements above it, up to 8, nearest the top last.
        let above = lists.special.suffix(8).filter { $0 > index }
        guard let topmost = above.last else { return pop(to: index) }
        if above.count < 8 { pop(to: topmost + 1) }
        stack[index].isRemoved = true
        lists.htmlByName[name]?.removeLast()
    }

    /// The nearest HTML element named one of `names`, if it is in scope: nothing in `lists.scope` (or `also`) comes
    /// between it and the top.
    private func inScope(_ names: Set<String>, also extra: [Int] = []) -> Int? {
        let found = names.compactMap { lists.htmlByName[$0]?.last }.max() ?? -1
        return nearest(found >= 0 ? [found] : [], within: lists.scope, also: extra)
    }

    /// The nearest HTML element named one of `names`, if no `<table>` or `<template>` comes between it and the top.
    private func inTableScope(_ names: Set<String>) -> Int? {
        let found = names.compactMap { lists.htmlByName[$0]?.last }.max() ?? -1
        return nearest(found >= 0 ? [found] : [], within: lists.tableScope)
    }

    /// The last of `candidates`, if no boundary in `bounds` (or `extra`) is above it. A boundary may be the
    /// candidate itself: the element is in its own scope.
    private func nearest(_ candidates: [Int], within bounds: [Int], also extra: [Int] = []) -> Int? {
        guard let found = candidates.last else { return nil }
        let bound = max(bounds.last ?? -1, extra.last ?? -1)
        return found >= bound ? found : nil
    }

    /// Closes an open `<p>` in button scope.
    private mutating func closeP() {
        if let index = inScope(["p"], also: lists.buttons) { pop(to: index) }
    }

    /// A new `<li>`, `<dd>` or `<dt>` closes the nearest open one, unless a special element other than `<address>`,
    /// `<div>` and `<p>` comes first.
    private mutating func closeListItem(_ names: Set<String>) {
        let found = names.compactMap { lists.htmlByName[$0]?.last }.max() ?? -1
        if let index = nearest(found >= 0 ? [found] : [], within: lists.specialButAddressDivP) { pop(to: index) }
    }

    /// Pops SVG and MathML elements until the current node is HTML or an integration point.
    private mutating func popToHTMLContent() {
        while let top = stack.last, !top.isHTML, !top.isHTMLIntegrationPoint, !top.isMathMLTextIntegrationPoint {
            pop()
        }
    }

    private mutating func push(foreign tag: Tag, in namespace: Namespace) {
        let name = tag.name
        let encoding = TagScanner.asciiLowercased(tag.value("encoding") ?? "")
        push(Element(
            name: name, namespace: namespace,
            isHTMLIntegrationPoint: namespace == .svg ? Self.svgIntegrationPoints.contains(name)
                : name == "annotation-xml" && ["text/html", "application/xhtml+xml"].contains(encoding),
            isMathMLTextIntegrationPoint: namespace == .math && Self.mathMLTextIntegrationPoints.contains(name)))
    }

    private mutating func push(_ element: Element) {
        let index = stack.count
        stack.append(element)
        let name = element.name
        guard element.isHTML else {
            lists.foreignByName[name, default: []].append(index)
            let isBoundary = element.namespace == .svg ? Self.svgIntegrationPoints.contains(name)
                : Self.mathMLTextIntegrationPoints.contains(name) || name == "annotation-xml"
            if isBoundary {
                lists.special.append(index)
                lists.specialButAddressDivP.append(index)
                lists.scope.append(index)
            }
            return
        }
        lists.html.append(index)
        lists.htmlByName[name, default: []].append(index)
        if Self.special.contains(name) {
            lists.special.append(index)
            if !["address", "div", "p"].contains(name) { lists.specialButAddressDivP.append(index) }
        }
        if Self.scopeBoundaries.contains(name) { lists.scope.append(index) }
        if name == "ol" || name == "ul" { lists.lists.append(index) }
        if name == "button" { lists.buttons.append(index) }
        if name == "table" || name == "template" { lists.tableScope.append(index) }
        if Self.headings.contains(name) { lists.headings.append(index) }
    }

    /// Pops the current node, and any taken-out elements it leaves on top.
    private mutating func pop() {
        repeat {
            let index = stack.count - 1
            let element = stack.removeLast()
            func drop(_ list: inout [Int]) {
                if list.last == index { list.removeLast() }
            }
            drop(&lists.html)
            drop(&lists.special)
            drop(&lists.specialButAddressDivP)
            drop(&lists.scope)
            drop(&lists.lists)
            drop(&lists.buttons)
            drop(&lists.tableScope)
            drop(&lists.headings)
            if element.isHTML {
                drop(&lists.htmlByName[element.name, default: []])
            } else {
                drop(&lists.foreignByName[element.name, default: []])
            }
        } while stack.last?.isRemoved == true
    }

    /// Pops elements until the one at `index` is popped.
    private mutating func pop(to index: Int) {
        while stack.count > index { pop() }
    }
}
