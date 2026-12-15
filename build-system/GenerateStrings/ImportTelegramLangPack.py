# MATTERMOST: imports one of Telegram's official iOS language packs as a bundled translation
# (Telegram/Telegram-iOS/<lang>.lproj/Localizable.strings; docs/design/localization.md, docs/relay-ru-locale.md).
#
# Telegram-iOS downloads its languages from Telegram's servers (`langpack.getLangPack`). Relay never talks to
# Telegram, so it bundles the same pack instead, taken from the public export of Telegram's translations platform:
#
#   curl -sSL -OJ https://translations.telegram.org/<lang>/ios/export      # e.g. ios_ru_v23491797.strings
#   python3 build-system/GenerateStrings/ImportTelegramLangPack.py --pack ios_ru_v23491797.strings \
#       --english Telegram/Telegram-iOS/en.lproj/Localizable.strings --language ru \
#       --output Telegram/Telegram-iOS/ru.lproj/Localizable.strings
#
# The pack follows Telegram's current key set, which is newer than this fork's English. Only keys this build has in
# English are kept (a plural form needs only its key's plural family there), and a value that uses a positional
# argument English does not have for that key is dropped (the generated accessors fill arguments by index), the
# same two rules MergeStrings.py checks at build time. Dropped keys fall back to English at runtime, as they do in
# Telegram. Relay's branded overrides are not applied here: they live in <lang>.lproj/Relay.strings, which the
# build merges over this file and requires for every key Relay overrides in English.
import argparse
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from GenerateStrings import parse_strings  # noqa: E402
from MergeStrings import _argument_indices, _entries, _plural, _read  # noqa: E402


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pack', required=True, help="the exported pack (ios_<lang>_v<version>.strings)")
    parser.add_argument('--english', required=True, help="upstream's en.lproj/Localizable.strings")
    parser.add_argument('--language', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--report', help='write the dropped keys and why to this file')
    args = parser.parse_args()

    version = re.search(r'_v(\d+)', os.path.basename(args.pack))
    english = {entry['key']: entry['value'] for entry in parse_strings(args.english)}
    families = {}
    for key, value in english.items():
        match = _plural.match(key)
        if match is not None:
            families.setdefault(match.group(1), set()).update(_argument_indices(value))

    values = {entry['key']: entry['value'] for entry in parse_strings(args.pack)}
    kept = []
    seen = set()
    dropped = []
    for key, _, _, line in _entries(_read(args.pack)):
        if key in seen:
            continue
        seen.add(key)
        value = values.get(key, '')
        match = _plural.match(key)
        if match is not None and match.group(1) in families:
            allowed = families[match.group(1)]
        elif key in english:
            allowed = _argument_indices(english[key])
        else:
            dropped.append((key, 'not in this build'))
            continue
        extra = _argument_indices(value) - allowed
        if extra:
            dropped.append((key, 'argument(s) %s that English does not have' % ', '.join(str(i + 1) for i in sorted(extra))))
            continue
        kept.append(line)

    header = [
        '// Telegram for iOS, official "%s" language pack%s, from https://translations.telegram.org/%s/ios/export' % (
            args.language, ' v%s' % version.group(1) if version else '', args.language),
        '// (Telegram\'s public translations platform; the keys this build has in English). Imported by',
        '// build-system/GenerateStrings/ImportTelegramLangPack.py; Relay\'s overrides are in Relay.strings beside it.',
        '',
    ]
    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, 'w', encoding='utf-8') as file:
        file.write('\n'.join(header + kept) + '\n')

    english_keys = set(english.keys())
    translated = {line_key for line_key, _, _, _ in _entries('\n'.join(kept))} & english_keys
    # A translation that names Telegram where English does not ("в облаке Telegram" for "in the cloud") needs a Relay
    # override in <lang>.lproj/Relay.strings when its screen is one Relay keeps; MergeStrings only checks the keys
    # Relay already overrides in English. Listed in the report.
    kept_values = {line_key: values.get(line_key, '') for line_key, _, _, _ in _entries('\n'.join(kept))}
    telegram = sorted(key for key, value in kept_values.items()
                      if re.search('Telegram|Телеграм', value) and key in english and 'Telegram' not in english[key])
    summary = '%s: kept %d keys (%d of %d English keys translated), dropped %d; %d name Telegram where English does not' % (
        args.language, len(kept), len(translated), len(english_keys), len(dropped), len(telegram))
    print(summary)
    if args.report:
        with open(args.report, 'w', encoding='utf-8') as file:
            file.write(summary + '\n')
            for key, reason in dropped:
                file.write('%s\t%s\n' % (key, reason))
            for key in telegram:
                file.write('%s\tnames Telegram where English does not: override it in Relay.strings if Relay shows it\n' % key)


if __name__ == '__main__':
    main()
