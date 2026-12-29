// booksync fork (todo egg4): chapter titles split into label and name.
import 'package:abs_wear/player/components/chapter_title.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ChapterTitle p(String s) => ChapterTitle.parse(s);

  test('HPMOR titles: track number dropped, chapter number as label', () {
    expect(
      p('001 - Chapter 1 - A Day of Very Low Probabilty'),
      const ChapterTitle('Chapter 1', 'A Day of Very Low Probabilty'),
    );
    expect(
      p(
        '002 - Chapters 2 & 3 - Everything I Believe Is False & Comparing '
        'Reality to Its Alternatives',
      ),
      const ChapterTitle(
        'Chapters 2 & 3',
        'Everything I Believe Is False & Comparing Reality to Its '
            'Alternatives',
      ),
    );
    expect(
      p('101 - Chapter 86d - Multiple Hypothesis Testing'),
      const ChapterTitle('Chapter 86d', 'Multiple Hypothesis Testing'),
    );
    // A dash inside the name stays in the name.
    expect(
      p('139 - Chapter 122a - Something to Protect - Hermione Granger'),
      const ChapterTitle(
        'Chapter 122a',
        'Something to Protect - Hermione Granger',
      ),
    );
  });

  test('other common shapes', () {
    expect(
      p('Chapter 1: A Long-expected Party'),
      const ChapterTitle('Chapter 1', 'A Long-expected Party'),
    );
    expect(p('Ch. 12 - Fire'), const ChapterTitle('Ch. 12', 'Fire'));
    expect(p('Part IV: The End'), const ChapterTitle('Part IV', 'The End'));
    // A bare track number becomes the label.
    expect(p('07 - The Name'), const ChapterTitle('7', 'The Name'));
    expect(p('7. The Name'), const ChapterTitle('7', 'The Name'));
  });

  test('titles with no name stay whole', () {
    expect(p('Chapter 5'), const ChapterTitle(null, 'Chapter 5'));
    expect(p('Prologue'), const ChapterTitle(null, 'Prologue'));
    expect(p('001'), const ChapterTitle(null, '001'));
    expect(p(''), const ChapterTitle(null, ''));
    // A word that only starts like a label.
    expect(
      p('Chapterhouse - Dune'),
      const ChapterTitle(null, 'Chapterhouse - Dune'),
    );
    // Not a number: a name that starts with "Book".
    expect(
      p('Book of Shadows - Intro'),
      const ChapterTitle(null, 'Book of Shadows - Intro'),
    );
  });
}
