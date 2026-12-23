/// The one table of file extensions whose bytes a browser renders natively.
/// Everything outside it is plain text or an opaque download.
module cydo.foundation.media_type;

import std.algorithm : all;
import std.ascii : isASCII;
import std.path : baseName;
import std.string : lastIndexOf, representation;
import std.typecons : Nullable, nullable;
import std.uni : toLower;

enum MediaKind { image, video, audio, pdf }

struct MediaType
{
	string mediaType;
	MediaKind kind;
}

Nullable!MediaType mediaTypeOf(string path)
{
	auto name = path.baseName;
	auto dot = name.lastIndexOf('.');
	if (dot < 0 || !name[dot .. $].representation.all!isASCII)
		return Nullable!MediaType.init;
	switch (name[dot .. $].toLower)
	{
	case ".png": return MediaType("image/png", MediaKind.image).nullable;
	case ".jpg", ".jpeg": return MediaType("image/jpeg", MediaKind.image).nullable;
	case ".gif": return MediaType("image/gif", MediaKind.image).nullable;
	case ".webp": return MediaType("image/webp", MediaKind.image).nullable;
	case ".mp4", ".m4v": return MediaType("video/mp4", MediaKind.video).nullable;
	case ".webm": return MediaType("video/webm", MediaKind.video).nullable;
	case ".ogv": return MediaType("video/ogg", MediaKind.video).nullable;
	case ".mov": return MediaType("video/quicktime", MediaKind.video).nullable;
	case ".mkv": return MediaType("video/x-matroska", MediaKind.video).nullable;
	case ".mp3": return MediaType("audio/mpeg", MediaKind.audio).nullable;
	case ".m4a": return MediaType("audio/mp4", MediaKind.audio).nullable;
	case ".aac": return MediaType("audio/aac", MediaKind.audio).nullable;
	case ".wav": return MediaType("audio/wav", MediaKind.audio).nullable;
	case ".flac": return MediaType("audio/flac", MediaKind.audio).nullable;
	case ".ogg", ".oga", ".opus": return MediaType("audio/ogg", MediaKind.audio).nullable;
	case ".pdf": return MediaType("application/pdf", MediaKind.pdf).nullable;
	default: return Nullable!MediaType.init;
	}
}

unittest
{
	static struct Case
	{
		string mediaType;
		MediaKind kind;
		string[] extensions;
	}
	foreach (test; [
		Case("image/png", MediaKind.image, ["png"]),
		Case("image/jpeg", MediaKind.image, ["jpg", "jpeg"]),
		Case("image/gif", MediaKind.image, ["gif"]),
		Case("image/webp", MediaKind.image, ["webp"]),
		Case("video/mp4", MediaKind.video, ["mp4", "m4v"]),
		Case("video/webm", MediaKind.video, ["webm"]),
		Case("video/ogg", MediaKind.video, ["ogv"]),
		Case("video/quicktime", MediaKind.video, ["mov"]),
		Case("video/x-matroska", MediaKind.video, ["mkv"]),
		Case("audio/mpeg", MediaKind.audio, ["mp3"]),
		Case("audio/mp4", MediaKind.audio, ["m4a"]),
		Case("audio/aac", MediaKind.audio, ["aac"]),
		Case("audio/wav", MediaKind.audio, ["wav"]),
		Case("audio/flac", MediaKind.audio, ["flac"]),
		Case("audio/ogg", MediaKind.audio, ["ogg", "oga", "opus"]),
		Case("application/pdf", MediaKind.pdf, ["pdf"]),
	])
		foreach (extension; test.extensions)
			assert(mediaTypeOf("/dir.txt/file." ~ extension) == MediaType(test.mediaType, test.kind).nullable,
				extension);
	assert(mediaTypeOf("CLIP.MP4").get.mediaType == "video/mp4");
	assert(mediaTypeOf("/dir/.png").get.kind == MediaKind.image);
	foreach (path; ["page.html", "image.svg", "data.xml", "README", "/dir.mp4/file", "clip.mp4.txt", "clip.mp\u0134"])
		assert(mediaTypeOf(path).isNull, path);
}
