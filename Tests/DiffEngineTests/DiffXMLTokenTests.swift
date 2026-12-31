import Testing

@testable import DiffEngine

@Suite("XML token integrity")
struct DiffXMLTokenTests {
  private func checkTokens(_ source: String, _ expected: [String]) {
    let bytes = Array(source.utf8)
    let tokens = DiffEngine.markupTokens(source)
    #expect(tokens.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
    #expect(tokens.flatMap { Array($0.utf8) } == bytes)
    let slices = DiffEngine.markupTokenSlices(in: bytes, maxTokens: expected.count)
    #expect(slices?.map { Array(bytes[$0.start..<$0.end]) } == expected.map { Array($0.utf8) })
    let limited = DiffEngine.markupTokenSlices(in: bytes, maxTokens: expected.count - 1)
    #expect(limited == nil)
  }

  @Test func referencesRemainWholeInTextAndAttributes() {
    checkTokens("<w>A&amp;B&#38;&#x1F469;&नाम;</w>",
                ["<w>", "A", "&amp;", "B", "&#38;", "&#x1F469;", "&नाम;", "</w>"])
    let pair = DiffEngine.refine(old: "<w>&amp;</w>", new: "<w>&lt;</w>", markup: true)
    #expect(pair.old == [.unchanged("<w>"), .changed("&amp;"), .unchanged("</w>")])
    #expect(pair.new == [.unchanged("<w>"), .changed("&lt;"), .unchanged("</w>")])
    let attribute = DiffEngine.refine(
      old: #"<w xml:id="a&#x41;b">x</w>"#, new: #"<w xml:id="a&#65;b">x</w>"#, markup: true)
    #expect(attribute.old == [.unchanged("<w xml:id=\"a"), .changed("&#x41;"), .unchanged("b\">x</w>")])
    #expect(attribute.new == [.unchanged("<w xml:id=\"a"), .changed("&#65;"), .unchanged("b\">x</w>")])
    #expect(DiffEngine.bag("a&amp;b", markup: true).count == 3)
    #expect(DiffEngine.likeness(
      DiffEngine.bag("&amp;", markup: true), DiffEngine.bag("&lt;", markup: true)) == 0)
  }

  @Test func changedCombiningMarkCannotSeparateAReferenceFromItsTerminator() {
    let pair = DiffEngine.refine(old: "A&amp;\u{301}!", new: "A&amp;\u{300}!", markup: true)
    #expect(pair.old == [.unchanged("A"), .changed("&amp;\u{301}"), .unchanged("!")])
    #expect(pair.new == [.unchanged("A"), .changed("&amp;\u{300}"), .unchanged("!")])
  }

  @Test func unclosedAndInvalidReferencesRemainLiteral() {
    checkTokens("&bad &#; &#x; &amp",
                ["&", "bad", " ", "&", "#", ";", " ", "&", "#", "x", ";", " ", "&", "amp"])
    var huge = "&#"
    huge.append(String(repeating: "9", count: 20_000))
    huge.append(";")
    checkTokens(huge, [huge])
    checkTokens("x < y <w>z</w>", ["x", " ", "<", " ", "y", " ", "<w>", "z", "</w>"])
    checkTokens("a<w", ["a", "<", "w"])
  }

  @Test func bareLessThanBeforeApostrophesEntitiesAndGreaterThanPreservesMarkup() {
    checkTokens(
      "x < y don't <w>z</w>",
      ["x", " ", "<", " ", "y", " ", "don", "'", "t", " ", "<w>", "z", "</w>"])
    checkTokens(
      "x < y &amp; <w>z</w>",
      ["x", " ", "<", " ", "y", " ", "&amp;", " ", "<w>", "z", "</w>"])
    checkTokens(
      "x < y > <w>z</w>",
      ["x", " ", "<", " ", "y", " ", ">", " ", "<w>", "z", "</w>"])
    checkTokens(
      "x <y &amp; <w>z</w>",
      ["x", " ", "<", "y", " ", "&amp;", " ", "<w>", "z", "</w>"])
    checkTokens(
      "x </ y > <w>z</w>",
      ["x", " ", "<", "/", " ", "y", " ", ">", " ", "<w>", "z", "</w>"])
    checkTokens(
      "x <5 > <w>z</w>",
      ["x", " ", "<", "5", " ", ">", " ", "<w>", "z", "</w>"])
    checkTokens("<नाम>a</नाम>", ["<नाम>", "a", "</नाम>"])

    let contractionPair = DiffEngine.refine(
      old: "x < y don't <w>a</w>",
      new: "x < y don't <w>b</w>",
      markup: true)
    #expect(contractionPair.old == [.unchanged("x < y don't <w>"), .changed("a"), .unchanged("</w>")])
    #expect(contractionPair.new == [.unchanged("x < y don't <w>"), .changed("b"), .unchanged("</w>")])

    let entityPair = DiffEngine.refine(
      old: "x < y &amp; <w>z</w>",
      new: "x < y &lt; <w>z</w>",
      markup: true)
    #expect(entityPair.old == [.unchanged("x < y "), .changed("&amp;"), .unchanged(" <w>z</w>")])
    #expect(entityPair.new == [.unchanged("x < y "), .changed("&lt;"), .unchanged(" <w>z</w>")])

    #expect(!DiffEngine.hasUnclosedTag("x < y don't "))
    #expect(DiffEngine.hasUnclosedTag("x <w title='a"))
  }

  @Test func declarationsKeepInternalSubsetsWithQuotesCommentsAndInstructions() {
    let dtd = #"<!DOCTYPE TEI [<!ENTITY a "a>b"><!-- ]> --><?pi ]> ?><!ELEMENT TEI (#PCDATA)>]>"#
    var source = dtd
    source.append("<TEI>&a;</TEI>")
    checkTokens(source, [dtd, "<TEI>", "&a;", "</TEI>"])
    #expect(DiffEngine.bag(dtd, markup: true).count == 1)
    #expect(!DiffEngine.hasUnclosedTag(dtd))
    #expect(DiffEngine.hasUnclosedTag("<!DOCTYPE TEI [<!ELEMENT TEI EMPTY>"))
    checkTokens(#"<w a='>' b=">"><!-- > --><![CDATA[<x>]]><?p > ?></w>"#, [
      #"<w a='>' b=">">"#, "<!-- > -->", "<![CDATA[<x>]]>", "<?p > ?>", "</w>",
    ])
  }

  @Test func whitespaceInsideOpaqueMarkupStillChangesTheEntireToken() {
    for (before, after) in [
      ("<!--a b-->", "<!--a  b-->"),
      ("<![CDATA[a b]]>", "<![CDATA[a  b]]>"),
      ("<?pi a b?>", "<?pi a  b?>"),
    ] {
      let lines = DiffEngine.lines(old: before, new: after, markup: true)
      #expect(lines.first?.segments == [.changed(before)])
      #expect(lines.last?.segments == [.changed(after)])
    }
  }

  @Test func quotedGreaterThanDoesNotAllowSlidingIntoAttribute() {
    let prefix = #"<w title="a>b "#
    #expect(DiffEngine.hasUnclosedTag(prefix))
    #expect(!DiffEngine.hasUnclosedTag(#"<w title="a>b ">"#))
    let result = DiffEngine.balancedSlides([(.equal, prefix), (.insert, " "), (.equal, "z\">")])
    #expect(result.count == 3)
    #expect(result.first?.1.utf8.elementsEqual(prefix.utf8) == true)
    #expect(result.last?.1.utf8.elementsEqual("z\">".utf8) == true)
  }

  @Test func deletingAttributeOrElementDoesNotDropOldBytes() {
    let attribute = DiffEngine.refine(old: "<w n='1'>कि</w>", new: "<w>कि</w>", markup: true)
    #expect(attribute.old == [.unchanged("<w"), .changed(" n='1'"), .unchanged(">कि</w>")])
    #expect(attribute.new == [.unchanged("<w>कि</w>")])
    let words = DiffEngine.refine(
      old: "<w>a</w> <w>कि</w> <w>b</w>", new: "<w>a</w> <w>b</w>", markup: true)
    #expect(words.old == [.unchanged("<w>a</w>"), .changed(" <w>कि</w>"), .unchanged(" <w>b</w>")])
    #expect(words.new == [.unchanged("<w>a</w> <w>b</w>")])
  }
}
