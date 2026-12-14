module cydo.agent.drivers.pi.image_echo;

import cydo.agent.drivers.pi.rpc : Image, MessageContent;
import std.algorithm : any, filter, findSplit, map, startsWith;
import std.ascii : isWhite;
import std.base64 : Base64, Base64Exception, Base64Impl;
import std.conv : ConvException, to;
import std.exception : enforce;
import std.format : format;
import std.math : floor;
import std.string : split, strip, toLower;
import std.typecons : Nullable, nullable;

package struct ImageDimensions
{
	uint width;
	uint height;
}

private ubyte[] decodeImageData(string encoded)
{
	alias UnpaddedBase64 = Base64Impl!('+', '/', Base64.NoPadding);
	auto data = encoded.findSplit("=")[0];
	if (data.any!(c => isWhite(c) || c == '-' || c == '_'))
		data = data.filter!(c => !isWhite(c)).map!(c => c == '-' ? '+' : c == '_' ? '/' : c).to!string;
	return UnpaddedBase64.decode(data);
}

package Nullable!ImageDimensions sniffDimensions(string data)
{
	auto bytes = decodeImageData(data);
	uint little(size_t offset, size_t count)
	{
		uint value;
		foreach_reverse (b; bytes[offset .. offset + count])
			value = (value << 8) | b;
		return value;
	}
	uint big(size_t offset, size_t count)
	{
		uint value;
		foreach (b; bytes[offset .. offset + count])
			value = (value << 8) | b;
		return value;
	}

	// Pi applies JPEG and WebP EXIF orientation before reading dimensions.
	bool transposed(const(ubyte)[] exif)
	{
		enum header = cast(const(ubyte)[]) "Exif\0\0";
		if (exif.length >= header.length && exif[0 .. header.length] == header)
			exif = exif[header.length .. $];
		if (exif.length < 8)
			return false;
		auto isLittle = exif[0 .. 2] == cast(const(ubyte)[]) "II";
		if (!isLittle && exif[0 .. 2] != cast(const(ubyte)[]) "MM")
			return false;

		uint read(size_t offset, size_t width)
		{
			auto start = cast(size_t) (exif.ptr - bytes.ptr) + offset;
			return isLittle ? little(start, width) : big(start, width);
		}
		auto directory = cast(size_t) read(4, 4);
		if (directory > exif.length - 2)
			return false;
		auto count = read(directory, 2);
		for (size_t field = directory + 2; count && exif.length - field >= 12; --count, field += 12)
		{
			if (read(field, 2) == 0x112)
			{
				auto orientation = read(field + 8, 2);
				return orientation >= 5 && orientation <= 8;
			}
		}
		return false;
	}

	string mime;
	if (bytes.startsWith(cast(const(ubyte)[]) "\x89PNG\r\n\x1a\n"))
		mime = "image/png";
	else if (bytes.startsWith(cast(const(ubyte)[]) "GIF8"))
		mime = "image/gif";
	else if (bytes.length >= 12 && bytes.startsWith(cast(const(ubyte)[]) "RIFF")
		&& bytes[8 .. 12] == cast(const(ubyte)[]) "WEBP")
		mime = "image/webp";
	else if (bytes.startsWith(cast(const(ubyte)[]) "\xff\xd8"))
		mime = "image/jpeg";
	else
		return Nullable!ImageDimensions.init;

	switch (mime)
	{
	case "image/png":
		if (bytes.length >= 24 && bytes[0 .. 8] == cast(const(ubyte)[]) "\x89PNG\r\n\x1a\n"
			&& bytes[12 .. 16] == cast(const(ubyte)[]) "IHDR")
			return nullable(ImageDimensions(big(16, 4), big(20, 4)));
		break;
	case "image/gif":
		if (bytes.length >= 10 && bytes[0 .. 3] == cast(const(ubyte)[]) "GIF")
			return nullable(ImageDimensions(little(6, 2), little(8, 2)));
		break;
	case "image/webp":
	{
		if (bytes.length < 25 || bytes[0 .. 4] != cast(const(ubyte)[]) "RIFF"
			|| bytes[8 .. 12] != cast(const(ubyte)[]) "WEBP")
			break;
		ImageDimensions size;
		switch (cast(const(char)[]) bytes[12 .. 16])
		{
		case "VP8X":
			if (bytes.length >= 30)
				size = ImageDimensions(little(24, 3) + 1, little(27, 3) + 1);
			break;
		case "VP8L":
			if (bytes[20] == 0x2f)
			{
				auto bits = little(21, 4);
				size = ImageDimensions((bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1);
			}
			break;
		case "VP8 ":
			if (bytes.length >= 30 && little(23, 3) == 0x2a019d)
				size = ImageDimensions(little(26, 2) & 0x3fff, little(28, 2) & 0x3fff);
			break;
		default:
			break;
		}
		if (!size.width || !size.height)
			break;
		for (size_t offset = 12; bytes.length - offset >= 8;)
		{
			auto length = cast(size_t) little(offset + 4, 4);
			auto start = offset + 8;
			if (length + (length & 1) > bytes.length - start)
				break;
			if (bytes[offset .. offset + 4] == cast(const(ubyte)[]) "EXIF")
				return nullable(transposed(bytes[start .. start + length])
					? ImageDimensions(size.height, size.width) : size);
			offset = start + length + (length & 1);
		}
		return nullable(size);
	}
	case "image/jpg":
	case "image/jpeg":
	{
		if (bytes.length < 4 || big(0, 2) != 0xffd8)
			break;
		bool transpose;
		ImageDimensions size;
		for (size_t offset = 2; offset + 3 < bytes.length;)
		{
			if (bytes[offset++] != 0xff)
				break;
			while (offset < bytes.length && bytes[offset] == 0xff)
				++offset;
			if (offset + 2 >= bytes.length)
				break;
			auto marker = bytes[offset++];
			auto length = big(offset, 2);
			if (marker == 0xda || marker == 0xd9 || length < 2 || length > bytes.length - offset)
				break;
			if (marker == 0xe1 && length >= 8
				&& bytes[offset + 2 .. offset + 8] == cast(const(ubyte)[]) "Exif\0\0")
				transpose = transposed(bytes[offset + 8 .. offset + length]);
			if (marker >= 0xc0 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc
				&& length >= 7)
				size = ImageDimensions(big(offset + 5, 2), big(offset + 3, 2));
			offset += length;
		}
		if (size.width && size.height)
			return nullable(transpose ? ImageDimensions(size.height, size.width) : size);
		break;
	}
	default:
		break;
	}
	throw new Exception("Pi image echo has no readable dimensions");
}

package string resizeNote(ImageDimensions original, ImageDimensions displayed)
{
	enforce(original.width && original.height && displayed.width && displayed.height
		&& displayed.width <= original.width && displayed.height <= original.height,
		"Pi image echo has invalid dimensions");
	// Pi divides as a JS Number, then rounds that binary64 value with toFixed(2).
	double scale = cast(double) original.width / displayed.width;
	auto hundredths = cast(ulong) floor(cast(real) scale * 100 + 0.5L);
	return format("[Image: original %sx%s, displayed at %sx%s. Multiply coordinates by %s.%02d to map to original image.]",
		original.width, original.height, displayed.width, displayed.height,
		hundredths / 100, hundredths % 100);
}

package string baseImageMime(string mime)
{
	auto parts = mime.findSplit(";");
	return parts[0].strip.toLower;
}

package string normalizedImageMime(string mime)
{
	switch (baseImageMime(mime))
	{
	case "image/png": return "image/png";
	case "image/jpg", "image/jpeg": return "image/jpeg";
	case "image/gif": return "image/gif";
	case "image/webp": return "image/webp";
	default: return null;
	}
}

private enum notePrefix = "[Image: original ";
private enum omittedResize = "[Image omitted: could not be resized below the inline image size limit.]";
private enum omittedConversion = "[Image omitted: could not be converted to a supported inline image format.]";
private enum conversionFormat = "[Image converted from %s to %s.]";

package bool parseResizeNote(string line, out ImageDimensions original, out ImageDimensions displayed)
{
	if (!line.startsWith(notePrefix))
		return false;
	auto sizes = line[notePrefix.length .. $].findSplit(", displayed at ");
	auto originalParts = sizes[0].findSplit("x");
	auto widthAndRest = sizes[2].findSplit("x");
	auto heightAndRest = widthAndRest[2].findSplit(". Multiply coordinates by ");
	try
	{
		original = ImageDimensions(originalParts[0].to!uint, originalParts[2].to!uint);
		displayed = ImageDimensions(widthAndRest[0].to!uint, heightAndRest[0].to!uint);
	}
	catch (ConvException)
		return false;
	return original.width && original.height && displayed.width && displayed.height
		&& displayed.width <= original.width && displayed.height <= original.height
		&& line == resizeNote(original, displayed);
}

private bool validResize(string line, const Image submitted, const MessageContent block)
{
	ImageDimensions original, displayed;
	if (!parseResizeNote(line, original, displayed))
		return false;
	// Header dimensions are meaningful for formats CyDo can sniff. Other
	// formats use the dimensions Pi decoded before re-encoding.
	try
	{
		auto source = sniffDimensions(submitted.data);
		auto target = sniffDimensions(block.data);
		return (source.isNull || source.get == original) && !target.isNull && target.get == displayed;
	}
	catch (Exception)
		return false;
}

private bool matchImages(const(Image)[] submitted, const(MessageContent)[] blocks, string[] hints)
{
	if (!submitted.length)
		return !blocks.length && !hints.length;

	auto image = submitted[0];
	auto mime = normalizedImageMime(image.mimeType);
	bool sameBytes;
	if (mime && blocks.length)
	{
		try
			sameBytes = decodeImageData(blocks[0].data) == decodeImageData(image.data);
		catch (Base64Exception)
			return false;
	}
	if (sameBytes && blocks[0].mimeType == mime)
		return matchImages(submitted[1 .. $], blocks[1 .. $], hints);
	if (!hints.length)
		return false;
	if (hints[0] == omittedResize || (!mime && hints[0] == omittedConversion))
		return matchImages(submitted[1 .. $], blocks, hints[1 .. $]);
	if (!blocks.length)
		return false;
	auto block = blocks[0];
	if (block.mimeType != "image/png" && block.mimeType != "image/jpeg")
		return false;
	if (mime)
		return !sameBytes && validResize(hints[0], image, block)
			&& matchImages(submitted[1 .. $], blocks[1 .. $], hints[1 .. $]);

	if (hints[0] != format(conversionFormat, baseImageMime(image.mimeType), block.mimeType))
		return false;
	// A note after conversion can belong to this block or the next image.
	if (hints.length > 1 && validResize(hints[1], image, block)
		&& matchImages(submitted[1 .. $], blocks[1 .. $], hints[2 .. $]))
		return true;
	return block.mimeType == "image/png" && matchImages(submitted[1 .. $], blocks[1 .. $], hints[1 .. $]);
}

package enum EchoMismatch { none, text, images }

package EchoMismatch echoMismatch(string message, const(Image)[] submitted, const(MessageContent)[] blocks)
{
	if (!blocks.length || blocks[0].type != "text" || !blocks[0].text.startsWith(message))
		return EchoMismatch.text;
	auto suffix = blocks[0].text[message.length .. $];
	string[] hints;
	if (suffix.length)
	{
		if (!suffix.startsWith("\n\n"))
			return EchoMismatch.text;
		if (suffix.length == 2)
			return EchoMismatch.images;
		hints = suffix[2 .. $].split("\n");
	}
	auto images = blocks[1 .. $];
	return !images.any!(b => b.type != "image") && matchImages(submitted, images, hints)
		? EchoMismatch.none : EchoMismatch.images;
}

@("Pi image echo uses oriented dimensions and JavaScript fixed-point rounding")
unittest
{
	// JPEG APP1 Exif Orientation=6, followed by a 4096x64 SOF0 header.
	enum jpeg = "\xff\xd8\xff\xe1\x00\x1eExif\0\0II\x2a\0\x08\0\0\0"
		~ "\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0"
		~ "\xff\xc0\x00\x07\x08\x00\x40\x10\x00\xff\xd9";
	assert(sniffDimensions(Base64.encode(cast(const(ubyte)[]) jpeg)).get
		== ImageDimensions(64, 4096));
	assert(resizeNote(ImageDimensions(201, 1), ImageDimensions(200, 1))
		== "[Image: original 201x1, displayed at 200x1. Multiply coordinates by 1.00 to map to original image.]");
	assert(resizeNote(ImageDimensions(9, 1), ImageDimensions(8, 1))
		== "[Image: original 9x1, displayed at 8x1. Multiply coordinates by 1.13 to map to original image.]");
}

@("Pi dimensions are sniffed from the header and MIME labels are normalized independently")
unittest
{
	import std.exception : assertThrown;

	enum png = "\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR\0\0\x10\0\0\0\0\x40";
	assert(sniffDimensions(Base64.encode(cast(const(ubyte)[]) png)).get == ImageDimensions(4096, 64));
	assert(sniffDimensions(Base64.encode(cast(const(ubyte)[]) "BM")).isNull);
	assertThrown!Exception(sniffDimensions(Base64.encode(cast(const(ubyte)[]) png[0 .. 21])));
	assert(normalizedImageMime("image/JPG") == "image/jpeg");
	assert(normalizedImageMime("image/png; charset=x") == "image/png");
	assert(normalizedImageMime("image/bmp") is null);
}

@("Pi echo matching backtracks when a resize note belongs to the image after conversion")
unittest
{
	import cydo.foundation.json : jsonParse;
	import cydo.agent.drivers.pi.rpc : classify, messageBlocks, Prompt, RecordType;
	import std.string : lineSplitter;

	auto lines = import("pi/rpc-image-ambiguous.ndjson").lineSplitter;
	auto prompt = jsonParse!Prompt(lines.front);
	lines.popFront();
	bool checked;
	foreach (line; lines)
	{
		auto record = classify(line).record;
		if (record.type != RecordType.message_start || record.message.role != "user")
			continue;
		auto blocks = messageBlocks(record.message.content);
		assert(blocks.length == 3 && prompt.images.length == 2);
		assert(echoMismatch(prompt.message, prompt.images, blocks) == EchoMismatch.none);
		assert(echoMismatch(prompt.message, prompt.images, blocks[0 .. 2]) == EchoMismatch.images);
		assert(echoMismatch("different prompt", prompt.images, blocks) == EchoMismatch.text);
		checked = true;
		break;
	}
	assert(checked);
}
