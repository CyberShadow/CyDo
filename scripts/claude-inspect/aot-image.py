#!/usr/bin/env python3
"""Read strings and candidate layouts from Claude's x64 BUNAOT01 v5/v6 image."""

import argparse
import mmap
import struct
from pathlib import Path


def coded_strings(data, count):
    # WebKit d5aeaf8c9da3, BUNAOT01 v6, AOTCodedTexts and AOTPrefixCode.
    # Eight strings share a prefix history and a single MSB-first bitstream.
    def context(byte):
        punctuation = b"\0.()_$ \"'[]"
        if 97 <= byte <= 122:
            return byte - 97
        if 65 <= byte <= 90:
            return 26
        if 48 <= byte <= 57:
            return 27
        index = punctuation.find(bytes([byte]))
        return 39 if index == -1 else 28 + index

    places = struct.unpack_from("<42I", data)
    index = places[-1] >> 6
    groups = (count + 7) // 8
    offsets = struct.unpack_from(f"<{groups}I", data, index)
    first = index + groups * 4
    ends = (*offsets[1:], len(data) - first)
    for group, (start, end) in enumerate(zip(offsets, ends)):
        if not 0 <= start < end <= len(data) - first:
            raise ValueError("invalid coded text group range")
        bits = data[first + start:first + end]
        position = 0

        def read(code):
            nonlocal position
            offset, shift = places[code] >> 6, places[code] & 63
            width = 64 - shift
            if not 1 <= width <= 15:
                raise ValueError("unsupported prefix code width")
            byte = position // 8
            prefix = int.from_bytes(bits[byte:byte + 3].ljust(3, b"\xff"), "big")
            prefix = (prefix >> (9 - position % 8)) & 0x7FFF
            value, length = struct.unpack_from("<BB", data, offset + 2 * (prefix >> (15 - width)))
            if not length:
                tail = offset + (2 << width)
                first_word, short_words = struct.unpack_from("<HH", data, tail)
                counts = data[tail + 4:tail + 19]
                values = tail + 19 + short_words
                for length in range(width + 1, 16):
                    word = (prefix >> (15 - length)) - first_word
                    if 0 <= word < counts[length - 1]:
                        value = data[values + word]
                        break
                    values += counts[length - 1]
                    first_word = (first_word + counts[length - 1]) << 1
                else:
                    raise ValueError("unsupported prefix code word")
            position += length
            if position > len(bits) * 8:
                raise ValueError("truncated coded text")
            return value

        previous = bytearray()
        for row in range(min(count - group * 8, 8)):
            if row:
                del previous[read(40):]
            while byte := read(context(previous[-1] if previous else 0)):
                previous.append(byte)
            yield previous.replace(b"\xc0\x80", b"\0").decode("utf-8", errors="backslashreplace")


def additional_strings(data, image, version, section):
    # WebKit d5aeaf8c9da3 AOTStoredStrings.cpp and AOTImageText.h, v6.
    # v5 uses the same text records and has one fewer image section.
    words, words_size = section(11)
    listed, listed_size = section(12)
    text, text_size = section(13)
    constants, constants_size = section(15)
    ranges_offset = 564 if version == 5 else 572
    word_count, coded_count, placed_count = struct.unpack_from("<III", data, image + ranges_offset)
    if word_count * 4 > words_size or placed_count * 8 > constants_size:
        raise ValueError("invalid AOT string table counts")

    def read(offset, length, wide=False):
        size = length * (2 if wide else 1)
        if offset + size > text_size:
            raise ValueError("AOT string record exceeds the text section")
        return data[text + offset:text + offset + size].decode(
            "utf-16le" if wide else "latin1", errors="backslashreplace"
        )

    for (word,) in struct.iter_unpack("<I", data[constants:constants + 4 * placed_count]):
        yield read(word >> 7, word & 127)

    for start, end in (
        (words, words + 4 * word_count),
        (constants + 4 * placed_count, constants + constants_size - 4 * placed_count),
    ):
        for (word,) in struct.iter_unpack("<I", data[start:end]):
            if not word & (1 << 27):
                continue  # These words name strings already read from the headers.
            if word & 0x80000000 or not word & 0x10000000:
                raise ValueError("unsupported AOT string word")
            index = 4 * (word & 0xFFFFFF)
            if index + 4 > listed_size:
                raise ValueError("invalid listed string index")
            location, = struct.unpack_from("<I", data, listed + index)
            if location & 255:
                offset, length = location >> 8, location & 255
            else:
                if index + 12 > listed_size:
                    raise ValueError("truncated listed string")
                offset, length = struct.unpack_from("<II", data, listed + index + 4)
            yield read(offset, length, bool(word & (1 << 24)))

    if coded_count:
        yield from coded_strings(data[words + 4 * word_count:words + words_size], coded_count)
    if version == 6:
        inlined, size = section(27)
        if size:
            count, = struct.unpack_from("<I", data, inlined)
            yield from coded_strings(data[inlined + 4:inlined + size], count)


def read_image(path, include_strings=False):
    with path.open("rb") as binary, mmap.mmap(binary.fileno(), 0, access=mmap.ACCESS_READ) as data:
        image = data.find(b"BUNAOT01")
        while image >= 0:
            if image % 4096 == 0 and image + 76 <= len(data):
                size, code = struct.unpack_from("<QQ", data, image + 32)
                if 0 < code < size <= len(data) - image:
                    break
            image = data.find(b"BUNAOT01", image + 1)
        if image < 0:
            raise ValueError(f"{path}: no page-aligned BUNAOT01 image")

        version, = struct.unpack_from("<I", data, image + 72)
        if version not in (5, 6):
            raise ValueError(f"{path}: unsupported BUNAOT01 image version {version}")

        def u32(offset):
            return struct.unpack_from("<I", data, offset)[0]

        def section(index):
            offset, length = struct.unpack_from("<II", data, image + 112 + index * 8)
            if offset + length > size:
                raise ValueError(f"{path}: section {index} exceeds the AOT image")
            return image + offset, length

        address, = struct.unpack_from("<Q", data, image + 56)
        text, text_size = section(13)
        headers, header_size = section(17)
        program, program_size = section(22)
        if data[program:program + 4] != b"CYPD" or header_size % 24:
            raise ValueError(f"{path}: unsupported string or program table format")

        names = {}
        for index, position in enumerate(range(headers, headers + header_size, 24)):
            length, pointer, flags = struct.unpack_from("<IQI", data, position + 4)
            offset = image + pointer - address
            latin1 = bool(flags & 4)
            end = offset + length * (1 if latin1 else 2)
            if length and text <= offset < end <= text + text_size:
                names[index] = data[offset:end].decode(
                    "latin1" if latin1 else "utf-16le", errors="backslashreplace"
                )

        table, count = struct.unpack_from("<II", data, program + 84)
        first_environment = u32(program + 32)
        if not 0 < first_environment <= count or table + count * 4 > program_size:
            raise ValueError(f"{path}: unsupported layout table format")
        layouts = {}
        for shape in range(1, first_environment):
            offset = u32(program + table + shape * 4)
            if not offset:
                continue
            position = program + offset
            if position + 32 > program + program_size:
                raise ValueError(f"{path}: invalid layout {shape} offset")
            if u32(position + 8) != shape:
                continue
            length, = struct.unpack_from("<H", data, position + 16)
            if offset + 32 + length * 12 > program_size:
                raise ValueError(f"{path}: invalid layout {shape} size")
            fields = {
                names.get(u32(position + 32 + entry * 12) & 0xFFFFFF)
                for entry in range(length)
            }
            if fields - {None}:
                layouts[shape] = (position, tuple(sorted(fields - {None})))
        if include_strings:
            seen = set(names.values())
            next_index = header_size // 24
            for value in additional_strings(data, image, version, section):
                if value not in seen:
                    names[next_index] = value
                    seen.add(value)
                    next_index += 1
        return names, layouts


def candidates(layouts):
    history_markers = {"api-request-route", "isolation-latch", "pr-link", "file-history-snapshot"}
    for _, fields in layouts.values():
        if "type" in fields:
            yield ("typed object", fields)
        elif len(history_markers.intersection(fields)) >= 3:
            yield ("history policy candidate", fields)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("strings", "layouts", "describe"):
        reader = commands.add_parser(command)
        reader.add_argument("binary", type=Path)
        if command == "describe":
            reader.add_argument("field")
    diff = commands.add_parser("diff")
    diff.add_argument("old", type=Path)
    diff.add_argument("new", type=Path)
    args = parser.parse_args()
    try:
        if args.command == "diff":
            _, before = read_image(args.old)
            _, after = read_image(args.new)
            old, new = set(candidates(before)), set(candidates(after))
            for sign, change in (("-", old - new), ("+", new - old)):
                for kind, fields in sorted(change):
                    print(f"{sign} {kind}: {', '.join(fields)}")
        else:
            names, layouts = read_image(args.binary, include_strings=args.command != "layouts")
            if args.command == "strings":
                for index, value in names.items():
                    print(index, ascii(value))
            elif args.command == "layouts":
                for shape, (offset, fields) in layouts.items():
                    print(f"{shape} {offset:#x}: {', '.join(map(ascii, fields))}")
            else:
                phrase = args.field.replace("_", " ").replace("-", " ").casefold()
                for index, value in names.items():
                    text = value.replace("_", " ").replace("-", " ").casefold()
                    if phrase in text and value != args.field:
                        print(index, ascii(value))
    except (ValueError, OSError, struct.error) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
