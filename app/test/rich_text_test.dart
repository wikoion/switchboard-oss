import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switchboard/src/ui/rich_text.dart';

List<String> runs(List<Run> rs) => [for (final r in rs) r.toString()];

void main() {
  test('plain text finds links but not trailing punctuation', () {
    expect(runs(linkify('See https://example.com/a?b=1. Thanks')), [
      'See ',
      'https://example.com/a?b=1|link',
      '. Thanks',
    ]);
    expect(runs(linkify('no links here')), ['no links here']);
  });

  test('bridge formatting becomes styled runs', () {
    // What mautrix-whatsapp sends for "*bold* _italic_ ~strike~ ```mono```".
    expect(runs(parseHtml('<strong>bold</strong> <em>italic</em> <del>strike</del> <code>mono</code>')), [
      'bold|b',
      ' ',
      'italic|i',
      ' ',
      'strike|s',
      ' ',
      'mono|code',
    ]);
  });

  test('nested styles combine', () {
    expect(runs(parseHtml('<b>a <i>b</i></b>')), ['a |b', 'b|b|i']);
  });

  test('the reply fallback is dropped', () {
    expect(
      runs(parseHtml('<mx-reply><blockquote>In reply to <a href="https://matrix.to/#/@a:x">@a:x</a></blockquote></mx-reply>Sure')),
      ['Sure'],
    );
  });

  test('matrix.to user links become mentions; other links stay links', () {
    expect(runs(parseHtml('Hi <a href="https://matrix.to/#/%40alice%3Aswitchboard.internal">Alice</a>, see <a href="https://example.com">this</a>')), [
      'Hi ',
      'Alice|@@alice:switchboard.internal',
      ', see ',
      'this|link',
    ]);
  });

  test('line breaks, paragraphs and lists', () {
    expect(parseHtml('one<br>two').map((r) => r.text).join(), 'one\ntwo');
    expect(parseHtml('<p>first</p><p>second</p>').map((r) => r.text).join(), 'first\nsecond');
    expect(parseHtml('<ul><li>a</li><li>b</li></ul>').map((r) => r.text).join(), '• a\n• b');
    expect(parseHtml('<ol><li>a</li><li>b</li></ol>').map((r) => r.text).join(), '1. a\n2. b');
  });

  test('links inside formatted text are found too', () {
    expect(runs(parseHtml('<em>read https://example.com now</em>')), [
      'read |i',
      'https://example.com|i|link',
      ' now|i',
    ]);
  });

  group('equations and code', () {
    test('maths elements become equations; currency stays text', () {
      final blocks = parseBlocks(
        r'Pay $5 or $10 for <span data-mx-maths="x^2"><code>x^2</code></span><div data-mx-maths="\frac{a}{b}"><code>\frac{a}{b}</code></div>after',
      );
      expect(blocks, hasLength(3));
      expect(runs((blocks[0] as TextBlock).runs), [r'Pay $5 or $10 for ', 'x^2|math']);
      expect((blocks[0] as TextBlock).runs.last.math, 'x^2');
      expect((blocks[1] as MathBlock).tex, r'\frac{a}{b}');
      expect(runs((blocks[2] as TextBlock).runs), ['after']);
    });

    test('code blocks are read whole, before links and equations', () {
      final blocks = parseBlocks(
        '<p>Run:</p>\n<pre><code class="language-python">url = "https://example.com"\n'
        '    total = \'\$x\$\'  # <b>not bold</b>\n</code></pre>\n<p>done</p>',
      );
      expect(blocks.map((b) => b.runtimeType), [TextBlock, CodeBlock, TextBlock]);
      final code = blocks[1] as CodeBlock;
      expect(code.language, 'python');
      expect(code.code, 'url = "https://example.com"\n    total = \'\$x\$\'  # not bold', reason: 'indentation and text kept, markup gone');
      expect(runs((blocks[2] as TextBlock).runs), ['done']);

      final untagged = parseBlocks('<pre><code>plain\n</code></pre>').single as CodeBlock;
      expect(untagged.language, isNull);
      expect(untagged.code, 'plain');
    });

    test("the message's line breaks are kept at block edges and in code", () {
      final code = parseBlocks('<pre><code>def f():<br>    return 1<br></code></pre>').single as CodeBlock;
      expect(code.code, 'def f():\n    return 1');

      // Presentation HTML for "Look:\n\n```\nx\n```\n\nthen": the blank lines stay.
      final blocks = parseBlocks('Look:<br><pre><code>x\n</code></pre><br>then');
      expect(blocks.map((b) => b.runtimeType), [TextBlock, CodeBlock, TextBlock]);
      expect((blocks[0] as TextBlock).runs.map((r) => r.text).join(), 'Look:\n');
      expect((blocks[2] as TextBlock).runs.map((r) => r.text).join(), '\nthen');

      // The newline after <br /> is only formatting.
      expect(parseHtml('<p>one<br />\ntwo</p>').map((r) => r.text).join(), 'one\ntwo');
    });

    test('link previews come from links shown outside code and equations', () {
      expect(previewLink('see https://a.example/x now', null), 'https://a.example/x');
      expect(previewLink('```\ncurl https://a.example\n```', '<pre><code>curl https://a.example\n</code></pre>'), isNull);
      expect(previewLink('`https://a.example`', '<code>https://a.example</code>'), isNull);
      expect(
        previewLink('x', '<pre><code>https://a.example</code></pre><p>then <a href="https://b.example">b</a></p>'),
        'https://b.example',
      );
      expect(previewLink('x', '<a href="https://matrix.to/#/@a:x">A</a> <a href="mailto:a@b.example">m</a>'), isNull);
      // The reply fallback quotes another message; its links are not this one's.
      expect(previewLink('x', '<mx-reply><a href="https://a.example">q</a></mx-reply>ok'), isNull);
    });

    test('inline code stays a styled run', () {
      expect(runs(parseHtml(r'<code>$x$</code> costs $5')), [r'$x$|code', r' costs $5']);
    });

    test('untagged code is labelled only when detection is sure', () {
      const python = 'def greet(name):\n    """Say hi."""\n    for i in range(3):\n        print(f"hi {name}")\n    return None';
      const typescript = 'interface User {\n  name: string;\n  age?: number;\n}\n'
          'export function greet(u: User): string {\n  return u.name;\n}';
      expect(detectLanguage(python), 'python');
      expect(detectLanguage(typescript), 'typescript');
      // As good, or nearly, in a related grammar: not labelled.
      const javascript =
          'const add = (a, b) => a + b;\nfunction main() {\n  console.log(add(1, 2));\n}\nmodule.exports = { main };';
      const c = '#include <stdio.h>\n\nint main(void) {\n    printf("hello\\n");\n    return 0;\n}';
      expect(detectLanguage(javascript), isNull, reason: 'also TypeScript');
      expect(detectLanguage(c), isNull, reason: 'C and C++ score the same');
      expect(detectLanguage('x = 1'), isNull);
      expect(detectLanguage('hello world\nthis is text'), isNull);
      expect(detectLanguage('import os\nprint(os.getcwd())'), isNull, reason: 'too short to tell from Dart or Ruby');

      expect(codeLanguage(const CodeBlock(python)), (label: 'python', language: 'python'));
      expect(codeLanguage(const CodeBlock('x = 1')), (label: null, language: null));
      // A tag wins over detection, aliases included.
      expect(codeLanguage(const CodeBlock(python, language: 'js')), (label: 'js', language: 'js'));
      // A tag the app has no grammar for still labels the block.
      expect(codeLanguage(const CodeBlock('+[-->-[>>+>-----<<]<--<---]>-.', language: 'brainfuck')),
          (label: 'brainfuck', language: null));
    });
  });

  group('MessageText', () {
    Future<void> show(WidgetTester tester, String html, {String body = ''}) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: ConstrainedBox(
              // A bubble at iPhone width.
              constraints: const BoxConstraints(maxWidth: 270),
              child: MessageText(body: body, html: html, style: const TextStyle(fontSize: 16), own: false),
            ),
          ),
        ),
      ));
    }

    testWidgets('equations are typeset inline and on their own line', (tester) async {
      await show(
        tester,
        r'Area <span data-mx-maths="\pi r^2"><code>\pi r^2</code></span> and'
        r'<div data-mx-maths="\begin{pmatrix}1&amp;2\\3&amp;4\end{pmatrix}"><code>m</code></div>'
        r'<div data-mx-maths="\begin{aligned}a &amp;= \sqrt{b}\\c &amp;= \frac{1}{2}\end{aligned}"><code>a</code></div>',
      );
      expect(find.byType(InlineMath), findsOneWidget);
      expect(find.byType(DisplayMath), findsNWidgets(2));
      expect(find.byType(Math), findsNWidgets(3));
      expect(find.byType(MathSource), findsNothing, reason: 'matrices and aligned rows are supported');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a linked equation keeps its link', (tester) async {
      await show(tester, '<a href="https://example.org"><span data-mx-maths="x^2"><code>x^2</code></span></a>');
      expect(find.byType(InlineMath), findsOneWidget);
      expect(
        find.ancestor(
          of: find.byType(InlineMath),
          matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.link == true),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('an equation that cannot be typeset shows its source', (tester) async {
      await show(tester, r'<div data-mx-maths="\frac{1}{"><code>\frac{1}{</code></div><span data-mx-maths="\nosuchcommand x">x</span>');
      expect(find.byType(MathSource), findsNWidgets(2));
      expect(find.text(r'$$\frac{1}{$$'), findsOneWidget);
      expect(find.text(r'$\nosuchcommand x$'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('code blocks are labelled, coloured and scroll sideways at iPhone width', (tester) async {
      const long = 'print("a very long line of python that is much wider than any phone bubble could ever be")';
      await show(tester, '<pre><code class="language-python">def f(x):\n    $long\n</code></pre>');
      expect(find.byType(CodeBlockView), findsOneWidget);
      expect(find.text('python'), findsOneWidget, reason: 'the language label');
      expect(tester.takeException(), isNull, reason: 'no overflow');

      final code = tester.widget<RichText>(
        find.descendant(of: find.byType(SingleChildScrollView), matching: find.byType(RichText)),
      );
      expect(code.softWrap, isFalse);
      final colours = <Color?>{};
      code.text.visitChildren((span) {
        colours.add(span.style?.color);
        return true;
      });
      expect(colours.length, greaterThan(1), reason: 'keywords and strings get their own colours');
      expect(code.text.toPlainText(), 'def f(x):\n    $long', reason: 'indentation kept');

      final scroll = find.byType(Scrollable).last;
      final position = tester.state<ScrollableState>(scroll).position;
      expect(position.maxScrollExtent, greaterThan(0));
      await tester.drag(scroll, const Offset(-200, 0));
      await tester.pump();
      expect(position.pixels, greaterThan(0));
    });

    testWidgets('ambiguous and unknown code stays plain and readable', (tester) async {
      await show(tester, '<pre><code>x = 1</code></pre><pre><code class="language-brainfuck">+[-.]</code></pre>');
      expect(find.byType(CodeBlockView), findsNWidgets(2));
      expect(find.text('brainfuck'), findsOneWidget);
      final texts = tester
          .widgetList<RichText>(find.descendant(of: find.byType(CodeBlockView), matching: find.byType(RichText)))
          .map((t) => t.text.toPlainText());
      expect(texts, containsAll(['x = 1', '+[-.]']));
    });

    testWidgets('plain messages and simple HTML keep a single text', (tester) async {
      await show(tester, '<strong>bold</strong> costs \$5');
      expect(find.byType(Column), findsNothing);
      expect(find.text(r'bold costs $5'), findsOneWidget);
      expect(tester.allRenderObjects.whereType<RenderParagraph>(), isNotEmpty);
    });
  });
}
