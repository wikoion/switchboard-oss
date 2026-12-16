#!/usr/bin/env python3
"""Writes catalog.json, the Linux app's emoji catalog, from iamcal/emoji-data.

    curl -LO https://raw.githubusercontent.com/iamcal/emoji-data/$REV/emoji.json
    python3 make_catalog.py emoji.json > catalog.json

REV is the pinned revision below. The catalog keeps, per emoji, its full
Unicode sequence, a label, its category, every shortcode alias and its five
skin-tone variants (if it has them), in the upstream sort order. Emoji of two
people that can each take their own tone also keep all 25 pairs of tones.
Only the bare skin-tone and hair components are left out.

Upstream marks some emoji obsoleted by a gendered sequence (runner by
man-running, family by man-woman-boy), for vendors that drew them that way.
They are still valid emoji in their own right, the gender-neutral ones, and
carry conventional shortcodes such as :runner: and :family:, so they stay.
"""

import json
import sys

REV = '13ee711e222ea17fe537bfea953c687866f16411'  # Emoji 17.0 (master, 2026-09-14)
UNICODE = '17.0'
TONES = ['1F3FB', '1F3FC', '1F3FD', '1F3FE', '1F3FF']


def chars(unified):
    return ''.join(chr(int(cp, 16)) for cp in unified.split('-'))


def label(e):
    name = e['name'] or e['short_name'].replace('_', ' ')
    return name.lower() if name.isupper() else name


def tones(e):
    """The five uniform tones, light to dark, or []."""
    variations = e.get('skin_variations') or {}
    out = []
    for t in TONES:
        # One person takes the tone alone; couples and groups take it twice.
        v = variations.get(t) or variations.get(f'{t}-{t}')
        if v is None:
            return []
        out.append(chars(v['unified']))
    return out


def pairs(e):
    """For two people who each take a tone: all 25 pairs, the first
    person's tone major, light to dark, or [] when the tones only go
    together."""
    variations = e.get('skin_variations') or {}
    if not any('-' in k for k in variations):
        return []
    out = []
    for a in TONES:
        for b in TONES:
            v = variations.get(f'{a}-{b}') or (variations.get(a) if a == b else None)
            if v is None:
                return []
            out.append(chars(v['unified']))
    return out


def main(path):
    records = [e for e in json.load(open(path, encoding='utf-8'))
               if e['category'] != 'Component']
    records.sort(key=lambda e: e['sort_order'])
    categories = []
    for e in records:
        if e['category'] not in categories:
            categories.append(e['category'])
    emoji = []
    for e in records:
        row = [categories.index(e['category']), chars(e['unified']), label(e), e['short_names']]
        if t := tones(e):
            row.append(t)
            if p := pairs(e):
                row.append(p)
        emoji.append(row)

    aliases = [a for row in emoji for a in row[3]]
    if len(aliases) != len(set(aliases)):
        sys.exit('an alias names two emoji')

    def dump(value):
        return json.dumps(value, ensure_ascii=False, separators=(',', ':'))

    # One emoji per line, so a catalog update reads as a diff.
    sys.stdout.write(
        '{"source":' + dump(f'https://github.com/iamcal/emoji-data/blob/{REV}/emoji.json')
        + ',\n"unicode":' + dump(UNICODE)
        + ',\n"categories":' + dump(categories)
        + ',\n"emoji":[\n' + ',\n'.join(dump(row) for row in emoji) + '\n]}\n')


if __name__ == '__main__':
    main(sys.argv[1])
