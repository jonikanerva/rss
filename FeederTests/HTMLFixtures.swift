import Foundation
import Testing

@testable import Feeder

/// One synthetic article body and the blocks that the macOS parser stores for
/// it. `DataWriter` stores these blocks, so a changed expectation changes stored
/// fields and needs a migration stage (`STACK.md` § 5).
nonisolated struct HTMLFixture: Sendable, CustomTestStringConvertible {
  let name: String
  let html: String
  let expected: [ArticleBlock]

  var testDescription: String { name }
}

nonisolated enum HTMLFixtures {
  static let nestedDivs =
    String(repeating: "<div>", count: 40) + "<p>Deep paragraph</p>" + String(repeating: "</div>", count: 40)

  /// Deeper than the libxml2 front end gives to the block walker, but within
  /// the depth that libxml2 parses.
  static let walkerDeepDivs =
    "<p>Before caf&eacute;</p>" + String(repeating: "<div>", count: 150)
    + "<p>Deep <a href=\"https://example.com/deep\">link</a></p><script>var hidden = 1;</script>"
    + String(repeating: "</div>", count: 150) + "<p>After</p>"

  /// Deeper than libxml2 parses. The walker recurses once for each level, so
  /// test this input only on a thread with a large stack, such as the main
  /// thread.
  static let deepDivs =
    "<p>Before</p>" + String(repeating: "<div>", count: 300) + "<p>Deep paragraph</p>"
    + String(repeating: "</div>", count: 300) + "<p>After</p>"

  static let all: [HTMLFixture] = [
    HTMLFixture(
      name: "empty input",
      html: "",
      expected: []
    ),
    HTMLFixture(
      name: "whitespace only",
      html: "   \n\t  ",
      expected: []
    ),
    HTMLFixture(
      name: "bare body text",
      html: "Plain words with no markup",
      expected: [
        .paragraph(text: "Plain words with no markup")
      ]
    ),
    HTMLFixture(
      name: "bare text before a paragraph",
      html: "Intro text <strong>bold</strong> tail<p>Next paragraph</p>",
      expected: [
        .paragraph(text: "Intro text"),
        .paragraph(text: "bold"),
        .paragraph(text: "tail"),
        .paragraph(text: "Next paragraph"),
      ]
    ),
    HTMLFixture(
      name: "text directly inside a div",
      html: "<div>Text <em>inside</em> a div</div>",
      expected: [
        .paragraph(text: "Text"),
        .paragraph(text: "inside"),
        .paragraph(text: "a div"),
      ]
    ),
    HTMLFixture(
      name: "inline element at block level",
      html: "<strong>Bold alone</strong><span>Span alone</span>",
      expected: [
        .paragraph(text: "Bold alone"),
        .paragraph(text: "Span alone"),
      ]
    ),
    HTMLFixture(
      name: "source newlines in a paragraph",
      html: "<p>Line one\nline two\n   indented line\tand a tab</p>",
      expected: [
        .paragraph(text: "Line one line two indented line and a tab")
      ]
    ),
    HTMLFixture(
      name: "trailing space inside strong",
      html: "<p>Start <strong>bold </strong>end</p>",
      expected: [
        .paragraph(text: "Start **bold** end")
      ]
    ),
    HTMLFixture(
      name: "leading space inside em",
      html: "<p>Start<em> italic</em> end</p>",
      expected: [
        .paragraph(text: "Start *italic* end")
      ]
    ),
    HTMLFixture(
      name: "spaces around a span",
      html: "<p>One <span> two </span> three</p>",
      expected: [
        .paragraph(text: "One two three")
      ]
    ),
    HTMLFixture(
      name: "space inside nested inline",
      html: "<p>Go <a href=\"https://example.com/a\"><strong> bold link </strong></a>now</p>",
      expected: [
        .paragraph(text: "Go [**bold link**](https://example.com/a) now")
      ]
    ),
    HTMLFixture(
      name: "line break followed by a newline",
      html: "<p>First line<br>\nSecond line<br>\n  Third line</p>",
      expected: [
        .paragraph(text: "First line\nSecond line\nThird line")
      ]
    ),
    HTMLFixture(
      name: "non-breaking spaces",
      html: "<p>a&nbsp;&nbsp;b &nbsp; c</p>",
      expected: [
        .paragraph(text: "a  b   c")
      ]
    ),
    HTMLFixture(
      name: "paragraphs",
      html: "<p>First paragraph</p><p>Second paragraph</p>",
      expected: [
        .paragraph(text: "First paragraph"),
        .paragraph(text: "Second paragraph"),
      ]
    ),
    HTMLFixture(
      name: "unclosed paragraphs",
      html: "<p>one<p>two<p>three",
      expected: [
        .paragraph(text: "one"),
        .paragraph(text: "two"),
        .paragraph(text: "three"),
      ]
    ),
    HTMLFixture(
      name: "headings",
      html: "<h1>Main title</h1><h3>Sub <a href=\"#part\">anchor</a></h3><h6>Small</h6>",
      expected: [
        .heading(level: 1, text: "Main title"),
        .heading(level: 3, text: "Sub [anchor](#part)"),
        .heading(level: 6, text: "Small"),
      ]
    ),
    HTMLFixture(
      name: "image with alt text",
      html: "<img src=\"https://example.com/a.jpg\" alt=\"Alt  text\"><p>Caption</p>",
      expected: [
        .image(url: "https://example.com/a.jpg", alt: "Alt text"),
        .paragraph(text: "Caption"),
      ]
    ),
    HTMLFixture(
      name: "inline image",
      html: "<p>Before <img src=\"https://example.com/b.png\" alt=\"Inline\"> after</p>",
      expected: [
        .paragraph(text: "Before ![Inline](https://example.com/b.png) after")
      ]
    ),
    HTMLFixture(
      name: "non-ASCII image URL",
      html: "<img src=\"https://example.com/kuva-äö.jpg\" alt=\"Kuva\">",
      expected: [
        .image(url: "https://example.com/kuva-%C3%A4%C3%B6.jpg", alt: "Kuva")
      ]
    ),
    HTMLFixture(
      name: "link URL with space and non-ASCII",
      html: "<p><a href=\" https://example.com/sivu ä?q=ü&amp;r=1 \">Linkki</a></p>",
      expected: [
        .paragraph(text: "[Linkki](https://example.com/sivu%20%C3%A4?q=%C3%BC&r=1)")
      ]
    ),
    HTMLFixture(
      name: "link URL with reserved characters",
      html: "<p><a href=\"https://example.com/a\\b?c=&lt;d&gt;&amp;e={f}|g^h`i[j]#k%41\">Reserved</a></p>",
      expected: [
        .paragraph(text: "[Reserved](https://example.com/a/b?c=%3Cd%3E&e={f}|g^h`i[j]#k%41)")
      ]
    ),
    HTMLFixture(
      name: "horizontal rule and block break",
      html: "<p>Above</p><hr><br><p>Below</p>",
      expected: [
        .paragraph(text: "Above"),
        .divider,
        .paragraph(text: "Below"),
      ]
    ),
    HTMLFixture(
      name: "definition list",
      html: "<dl><dt>Term</dt><dd>Definition</dd></dl>",
      expected: [
        .paragraph(text: "Term"),
        .paragraph(text: "Definition"),
      ]
    ),
    HTMLFixture(
      name: "link around a paragraph",
      html: "<a href=\"https://example.com/c\"><p>Block link</p></a>",
      expected: [
        .paragraph(text: "Block link")
      ]
    ),
    HTMLFixture(
      name: "uppercase tags and attributes",
      html: "<IMG SRC=\"https://example.com/c.png\" ALT=\"Upper\"><P>Upper <B>case</B></P>",
      expected: [
        .image(url: "https://example.com/c.png", alt: "Upper"),
        .paragraph(text: "Upper **case**"),
      ]
    ),
    HTMLFixture(
      name: "inline formatting",
      html:
        "<p><b>b</b> <i>i</i> <s>s</s> <del>del</del> <strike>strike</strike> <u>u</u> <ins>ins</ins> <sub>sub</sub> <sup>sup</sup> <small>small</small> <mark>mark</mark> <abbr>abbr</abbr> <cite>cite</cite> <q>q</q> <kbd>kbd</kbd></p>",
      expected: [
        .paragraph(text: "**b** *i* ~~s~~ ~~del~~ ~~strike~~ u ins sub sup small mark abbr cite q kbd")
      ]
    ),
    HTMLFixture(
      name: "inline code",
      html: "<p>Use <code>a &lt; b</code> here</p>",
      expected: [
        .paragraph(text: "Use `a < b` here")
      ]
    ),
    HTMLFixture(
      name: "line break inside inline code",
      html: "<p><code>first<br>second</code> text</p>",
      expected: [
        .paragraph(text: "`first\nsecond` text")
      ]
    ),
    HTMLFixture(
      name: "word break opportunity",
      html: "<p>super<wbr>long</p>",
      expected: [
        .paragraph(text: "superlong")
      ]
    ),
    HTMLFixture(
      name: "entities",
      html: "<p>Tom &amp; Jerry &lt;3&gt; &quot;q&quot; &#39;s&nbsp;x&hellip; &mdash; &#x1F600; &eacute; &copy;</p>",
      expected: [
        .paragraph(text: "Tom & Jerry <3> \"q\" 's x… — 😀 é ©")
      ]
    ),
    HTMLFixture(
      name: "non-ASCII text",
      html: "<p>Hyvää päivää, äöå ÄÖÅ, naïve café, 日本語</p>",
      expected: [
        .paragraph(text: "Hyvää päivää, äöå ÄÖÅ, naïve café, 日本語")
      ]
    ),
    HTMLFixture(
      name: "pre with code",
      html: "<pre><code>  let x = 1\n\n  if x {\n    y()\n  }\n</code></pre>",
      expected: [
        .codeBlock(code: "  let x = 1\n\n  if x {\n    y()\n  }\n")
      ]
    ),
    HTMLFixture(
      name: "pre with plain text",
      html: "<pre>plain   text</pre>",
      expected: [
        .codeBlock(code: "plain   text\n")
      ]
    ),
    HTMLFixture(
      name: "pre with leading newline",
      html: "<pre>\nafter newline</pre>",
      expected: [
        .codeBlock(code: "after newline\n")
      ]
    ),
    HTMLFixture(
      name: "pre with line break",
      html: "<pre>first<br>second</pre>",
      expected: [
        .codeBlock(code: "first\nsecond\n")
      ]
    ),
    HTMLFixture(
      name: "pre with comment",
      html: "<pre>before<!-- note -->after</pre>",
      expected: [
        .codeBlock(code: "before note after\n")
      ]
    ),
    HTMLFixture(
      name: "pre with line feeds and carriage returns",
      html: "<pre>first\r\nsecond\rthird\n</pre>",
      expected: [
        .codeBlock(code: "first\nsecond\nthird\n\n")
      ]
    ),
    HTMLFixture(
      name: "pre with no-break space",
      html: "<pre>a&nbsp;b</pre>",
      expected: [
        .codeBlock(code: "a b\n")
      ]
    ),
    HTMLFixture(
      name: "pre ending with an element",
      html: "<pre>let x = 1\n<span>// done</span></pre>",
      expected: [
        .codeBlock(code: "let x = 1\n// done\n")
      ]
    ),
    HTMLFixture(
      name: "pre ending with a comment",
      html: "<pre>value<!-- note --></pre>",
      expected: [
        .codeBlock(code: "value note \n")
      ]
    ),
    HTMLFixture(
      name: "pre with tabs",
      html: "<pre>\tfunc main() {\n\t\treturn\n\t}\nab\tc</pre>",
      expected: [
        .codeBlock(code: " func main() {\n                return\n        }\nab      c\n")
      ]
    ),
    HTMLFixture(
      name: "unordered list",
      html: "<ul><li>One</li><li>Two <em>em</em></li></ul>",
      expected: [
        .list(ordered: false, items: ["One", "Two *em*"])
      ]
    ),
    HTMLFixture(
      name: "ordered list",
      html: "<ol><li>First</li><li>Second</li></ol>",
      expected: [
        .list(ordered: true, items: ["First", "Second"])
      ]
    ),
    HTMLFixture(
      name: "nested list",
      html: "<ul><li>Outer<ul><li>Inner</li></ul></li><li>Next</li></ul>",
      expected: [
        .list(ordered: false, items: ["OuterInner", "Next"])
      ]
    ),
    HTMLFixture(
      name: "unclosed list items",
      html: "<ul><li>one<li>two<li><b>three</ul>",
      expected: [
        .list(ordered: false, items: ["one", "two", "**three**"])
      ]
    ),
    HTMLFixture(
      name: "list item with paragraphs",
      html: "<ul><li><p>Item lead:</p><p><a href=\"https://example.com/d\">Item link</a></p></li></ul>",
      expected: [
        .list(ordered: false, items: ["Item lead:[Item link](https://example.com/d)"])
      ]
    ),
    HTMLFixture(
      name: "stray list item",
      html: "<li>Stray item</li>",
      expected: [
        .list(ordered: false, items: ["Stray item"])
      ]
    ),
    HTMLFixture(
      name: "stray list items between paragraphs",
      html: "<p>Before</p><li>Item a</li><li>Item b</li><p>After</p>",
      expected: [
        .paragraph(text: "Before"),
        .list(ordered: false, items: ["Item a", "Item b"]),
        .paragraph(text: "After"),
      ]
    ),
    HTMLFixture(
      name: "text directly inside ul",
      html: "<ul>Loose text<li>Item</li></ul>",
      expected: [
        .list(ordered: false, items: ["Loose text", "Item"])
      ]
    ),
    HTMLFixture(
      name: "paragraph directly inside ul",
      html: "<ul><p>Paragraph in list</p></ul>",
      expected: [
        .paragraph(text: "Paragraph in list")
      ]
    ),
    HTMLFixture(
      name: "blockquote with blocks",
      html: "<blockquote><p>Quote one</p><p>Quote two</p><ul><li>Point</li></ul></blockquote>",
      expected: [
        .blockquote(text: "Quote one\n\nQuote two\n\nPoint")
      ]
    ),
    HTMLFixture(
      name: "blocks with source whitespace inside list items",
      html: "<ul><li><p>Lead:</p>\n<p><a href=\"https://example.com/e\">Next</a></p>\n</li><li>Text\n<ul><li>Sub</li></ul> tail</li></ul>",
      expected: [
        .list(ordered: false, items: ["Lead:[Next](https://example.com/e)", "TextSubtail"])
      ]
    ),
    HTMLFixture(
      name: "blockquote with spaces between blocks",
      html: "<blockquote><p>One.</p> <p>Two</p> three <div>four</div></blockquote>",
      expected: [
        .blockquote(text: "One.\n\nTwo\n\nthree\n\nfour")
      ]
    ),
    HTMLFixture(
      name: "blockquote with line breaks",
      html: "<blockquote>Line A<br>\nLine B<br>\nLine C</blockquote>",
      expected: [
        .blockquote(text: "Line A\n\nLine B\n\nLine C")
      ]
    ),
    HTMLFixture(
      name: "table",
      html: "<table><tr><th>Head</th></tr><tr><td>Cell</td></tr></table><p>After table</p>",
      expected: [
        .paragraph(text: "After table")
      ]
    ),
    HTMLFixture(
      name: "video fallback link",
      html: "<video src=\"https://example.com/v.mp4\"><a href=\"https://example.com/v.mp4\">Download video</a></video>",
      expected: [
        .paragraph(text: "Download video")
      ]
    ),
    HTMLFixture(
      name: "audio fallback text",
      html: "<audio src=\"https://example.com/a.mp3\">Audio fallback</audio>",
      expected: [
        .paragraph(text: "Audio fallback")
      ]
    ),
    HTMLFixture(
      name: "picture with source",
      html:
        "<picture><source srcset=\"https://example.com/a.webp\"><img src=\"https://example.com/a.jpg\" alt=\"Picture\"></picture><p>After picture</p>",
      expected: [
        .image(url: "https://example.com/a.jpg", alt: "Picture"),
        .paragraph(text: "After picture"),
      ]
    ),
    HTMLFixture(
      name: "html5 sectioning",
      html:
        "<article><section><h2>Section title</h2><figure><img src=\"https://example.com/f.jpg\" alt=\"Figure\"><figcaption>Caption <time>today</time></figcaption></figure></section></article>",
      expected: [
        .heading(level: 2, text: "Section title"),
        .image(url: "https://example.com/f.jpg", alt: "Figure"),
        .paragraph(text: "Caption"),
        .paragraph(text: "today"),
      ]
    ),
    HTMLFixture(
      name: "nav header footer aside around paragraphs",
      html:
        "<nav><p>Nav text</p></nav><header><p>Header text</p></header><footer><p>Footer text</p></footer><aside><p>Aside text</p></aside><main><p>Main text</p></main>",
      expected: [
        .paragraph(text: "Nav text"),
        .paragraph(text: "Header text"),
        .paragraph(text: "Footer text"),
        .paragraph(text: "Aside text"),
        .paragraph(text: "Main text"),
      ]
    ),
    HTMLFixture(
      name: "unknown and custom elements",
      html: "<foo>Foo text</foo><custom-el>Custom text</custom-el><p>After <bar>inline unknown</bar> end</p>",
      expected: [
        .paragraph(text: "Foo text"),
        .paragraph(text: "Custom text"),
        .paragraph(text: "After inline unknown end"),
      ]
    ),
    HTMLFixture(
      name: "svg inline",
      html: "<p>Icon <svg><title>Icon title</title><text>Svg text</text></svg> after</p>",
      expected: [
        .paragraph(text: "Icon Svg text after")
      ]
    ),
    HTMLFixture(
      name: "details and summary",
      html: "<details><summary>Summary text</summary><p>Details text</p></details>",
      expected: [
        .paragraph(text: "Summary text"),
        .paragraph(text: "Details text"),
      ]
    ),
    HTMLFixture(
      name: "font element",
      html: "<p>Before</p><font color=\"red\">Font block</font><p>After <font size=\"2\">inline font</font> end</p>",
      expected: [
        .paragraph(text: "Before"),
        .paragraph(text: "After  end"),
      ]
    ),
    HTMLFixture(
      name: "legacy inline elements",
      html: "<p>A <big>big</big> B <tt>tt</tt> C <nobr>nobr</nobr> D <acronym>acr</acronym></p>",
      expected: [
        .paragraph(text: "A  B  C  D")
      ]
    ),
    HTMLFixture(
      name: "object and marquee",
      html: "<object data=\"https://example.com/o\"><p>Object fallback</p></object><marquee>Moving</marquee><p>Tail</p>",
      expected: [
        .paragraph(text: "Tail")
      ]
    ),
    HTMLFixture(
      name: "script style noscript",
      html: "<script>var x = '<p>no</p>';</script><style>p { color: red; }</style><noscript><p>Enable scripts</p></noscript><p>Visible</p>",
      expected: [
        .paragraph(text: "Visible")
      ]
    ),
    HTMLFixture(
      name: "form controls",
      html:
        "<form><label>Name</label><input value=\"v\"><button>Send</button><select><option>Opt</option></select></form><p>After form</p>",
      expected: [
        .paragraph(text: "After form")
      ]
    ),
    HTMLFixture(
      name: "video thumbnail link",
      html:
        "<a href=\"https://www.youtube.com/watch?v=abc123\" class=\"video-thumbnail\"><img src=\"https://i.ytimg.com/vi/abc123/hqdefault.jpg\" alt=\"Video\"><span class=\"play-icon\">▶</span></a><p>Video description</p>",
      expected: [
        .paragraph(text: "![Video](https://i.ytimg.com/vi/abc123/hqdefault.jpg)▶"),
        .paragraph(text: "Video description"),
      ]
    ),
    HTMLFixture(
      name: "newline at the start of an inline element",
      html: "<p>alpha<b>\nbeta</b> gamma</p>",
      expected: [
        .paragraph(text: "alpha**beta** gamma")
      ]
    ),
    HTMLFixture(
      name: "comment between words",
      html: "<p>Before<!-- hidden -->after</p>",
      expected: [
        .paragraph(text: "Beforeafter")
      ]
    ),
    HTMLFixture(
      name: "style inside a paragraph",
      html: "<p>Before <style>p { color: red; }</style> after</p>",
      expected: [
        .paragraph(text: "Before after")
      ]
    ),
    HTMLFixture(
      name: "select inside a paragraph",
      html: "<p>Pick <select><option>One</option></select> now</p>",
      expected: [
        .paragraph(text: "Pick  now")
      ]
    ),
    HTMLFixture(
      name: "carriage return in a paragraph",
      html: "<p>First\r\nSecond</p><p>Third</p>",
      expected: [
        .paragraph(text: "First Second"),
        .paragraph(text: "Third"),
      ]
    ),
    HTMLFixture(
      name: "carriage return in a lone paragraph",
      html: "<p>First\r\nSecond</p>",
      expected: [
        .paragraph(text: "First Second")
      ]
    ),
    HTMLFixture(
      name: "full document",
      html: "<!DOCTYPE html><html><head><title>Doc title</title><meta charset=\"utf-8\"></head><body><p>Body text</p></body></html>",
      expected: [
        .paragraph(text: "Body text")
      ]
    ),
    HTMLFixture(
      name: "xml declaration before one element",
      html: "<?xml version=\"1.0\"?><div><p>Line one\nline  two</p><p>Next</p></div>",
      expected: [
        .paragraph(text: "Line one\nline  two"),
        .paragraph(text: "Next"),
      ]
    ),
    HTMLFixture(
      name: "xml declaration",
      html: "<?xml version=\"1.0\"?><p>After declaration</p>",
      expected: [
        .paragraph(text: "After declaration")
      ]
    ),
    HTMLFixture(
      name: "frameset document",
      html: "<frameset><frame src=\"https://example.com/frame\"></frameset>",
      expected: []
    ),
    HTMLFixture(
      name: "moderate nesting",
      html: nestedDivs,
      expected: [
        .paragraph(text: "Deep paragraph")
      ]
    ),
    HTMLFixture(
      name: "nesting past the libxml2 depth limit",
      html: deepDivs,
      expected: [
        .paragraph(text: "Before"),
        .paragraph(text: "Deep paragraph"),
        .paragraph(text: "After"),
      ]
    ),
    HTMLFixture(
      name: "nesting past the walker depth limit",
      html: walkerDeepDivs,
      expected: [
        .paragraph(text: "Before café"),
        .paragraph(text: "Deep [link](https://example.com/deep)"),
        .paragraph(text: "After"),
      ]
    ),
    HTMLFixture(
      name: "misnested inline formatting",
      html: "<p><b>bold <i>both</b> italic</i></p>",
      expected: [
        .paragraph(text: "**bold *both* italic**")
      ]
    ),
    HTMLFixture(
      name: "word break before block content",
      html:
        "<div>Intro text<wbr>more<h2>Heading</h2><ul><li>one</li><li>two</li></ul><img src=\"https://example.com/i.png\" alt=\"i\"></div>",
      expected: [
        .paragraph(text: "Intro text"),
        .paragraph(text: "more"),
        .heading(level: 2, text: "Heading"),
        .list(ordered: false, items: ["one", "two"]),
        .image(url: "https://example.com/i.png", alt: "i"),
      ]
    ),
    HTMLFixture(
      name: "word break in a blockquote",
      html: "<blockquote>Quote words<wbr>more words<p>Para words</p></blockquote>",
      expected: [
        .blockquote(text: "Quote words\n\nmore words\n\nPara words")
      ]
    ),
    HTMLFixture(
      name: "word break in a figcaption",
      html: "<figure><figcaption>Caption<wbr>words<p>Para words</p></figcaption></figure>",
      expected: [
        .paragraph(text: "Caption"),
        .paragraph(text: "words"),
        .paragraph(text: "Para words"),
      ]
    ),
    HTMLFixture(
      name: "open paragraph before section",
      html: "<p>Intro text here<section><h2>Part</h2><p>Body</p></section>",
      expected: [
        .paragraph(text: "Intro text here"),
        .heading(level: 2, text: "Part"),
        .paragraph(text: "Body"),
      ]
    ),
    HTMLFixture(
      name: "open paragraph before header",
      html: "<p>Intro text here<header><h2>Part</h2><p>Body</p></header>",
      expected: [
        .paragraph(text: "Intro text here"),
        .heading(level: 2, text: "Part"),
        .paragraph(text: "Body"),
      ]
    ),
    HTMLFixture(
      name: "open paragraph before main",
      html: "<p>Intro text here<main><h2>Part</h2><p>Body</p></main>",
      expected: [
        .paragraph(text: "Intro text here"),
        .heading(level: 2, text: "Part"),
        .paragraph(text: "Body"),
      ]
    ),
    HTMLFixture(
      name: "open paragraph before details",
      html: "<p>Intro text here<details><summary>Summary</summary><p>Body</p></details>",
      expected: [
        .paragraph(text: "Intro text hereSummary"),
        .paragraph(text: "Body"),
      ]
    ),
    HTMLFixture(
      name: "menu with items after an open paragraph",
      html: "<p>Intro sentence here<menu><li>L</li></menu><p>Outro sentence here</p>",
      expected: [
        .paragraph(text: "Intro sentence here"),
        .list(ordered: false, items: ["L"]),
        .paragraph(text: "Outro sentence here"),
      ]
    ),
    HTMLFixture(
      name: "input outside a form",
      html: "<figure><figcaption>Caption<input value=\"v\">words<p>Para words</p></figcaption></figure>",
      expected: [
        .paragraph(text: "Caption"),
        .paragraph(text: "Para words"),
      ]
    ),
    HTMLFixture(
      name: "emphasis around a paragraph",
      html: "<p>Before</p><em><p>Editor note</p></em><p>After</p>",
      expected: [
        .paragraph(text: "Before"),
        .paragraph(text: "*Editor note*"),
        .paragraph(text: "After"),
      ]
    ),
    HTMLFixture(
      name: "line break end tag",
      html: "<p>First</br>Second</p>",
      expected: [
        .paragraph(text: "First\nSecond")
      ]
    ),
    HTMLFixture(
      name: "rule inside inline code",
      html: "<p><code>first<hr>second</code></p>",
      expected: [
        .paragraph(text: "`first`"),
        .divider,
        .paragraph(text: "second"),
      ]
    ),
    HTMLFixture(
      name: "unescaped less-than in text",
      html: "<p>if a < b and c > d</p>",
      expected: [
        .paragraph(text: "if a < b and c > d")
      ]
    ),
    HTMLFixture(
      name: "less-than before a digit",
      html: "<p>I <3 this</p>",
      expected: [
        .paragraph(text: "I <3 this")
      ]
    ),
    HTMLFixture(
      name: "cdata section",
      html: "<p>Before<![CDATA[cdata text]]>after</p>",
      expected: [
        .paragraph(text: "Beforecdata textafter")
      ]
    ),
    HTMLFixture(
      name: "nul byte",
      html: "<p>a\u{0}b</p><p>Next</p>",
      expected: [
        .paragraph(text: "ab"),
        .paragraph(text: "Next"),
      ]
    ),
    HTMLFixture(
      name: "control character in an article",
      html: "<p>a\u{1}b</p><p>Next</p>",
      expected: [
        .paragraph(text: "ab"),
        .paragraph(text: "Next"),
      ]
    ),
    HTMLFixture(
      name: "control character in a short lone paragraph",
      html: "<p>a\u{1}b</p>",
      expected: [
        .paragraph(text: "a\u{1}b")
      ]
    ),
    HTMLFixture(
      name: "carriage return in a short lone paragraph",
      html: "<p>a\r\nb</p>",
      expected: [
        .paragraph(text: "a\nb")
      ]
    ),
  ]
}
