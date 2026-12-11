import std.exception : enforce;
import std.file : dirEntries, SpanMode;
import std.stdio : File, stderr, writeln;
import std.string : chomp;

import ae.utils.json;
import cydo.protocol : Base;
import cydo.protocol.references : ReferenceIndex;

@JSONPartial struct Frame
{
    string stream, driver;
    size_t seq;
    JSONFragment envelope, base, anchor_base, launcher_base, merge_base;
}

@JSONPartial struct Event
{
    string type;
}

@JSONPartial struct Envelope
{
    Event event;
    JSONFragment unconfirmedUserEvent;
}

int main(string[] args)
{
    enforce(args.length == 2, "usage: reference-parity CAPTURE_DIRECTORY");
    ReferenceIndex[string] streams;
    size_t frames, mismatches, files;

    foreach (path; dirEntries(args[1], "*.ndjson", SpanMode.shallow))
    {
        files++;
        foreach (line; File(path.name).byLine)
        {
            auto frame = jsonParse!Frame(line.chomp);
            auto index = frame.stream in streams;
            if (index is null)
            {
                streams[frame.stream] = ReferenceIndex(frame.driver);
                index = frame.stream in streams;
            }
            auto actual = index.commit(frame.seq, frame.envelope.json).base;
            frames++;
            void compare(string field, JSONFragment recorded, JSONFragment expected)
            {
                if (recorded.json == expected.json) return;
                auto envelope = jsonParse!Envelope(frame.envelope.json);
                auto eventType = envelope.unconfirmedUserEvent.json.length
                    ? "unconfirmedUserEvent" : envelope.event.type;
                mismatches++;
                writeln(frame.stream, "\t", frame.seq, "\t", eventType, "\t",
                    field, "\t", recorded.json.length ? recorded.json : "absent", "\t",
                    expected.json.length ? expected.json : "absent");
            }
            compare("base", frame.base, Base.wire(actual.primary));
            compare("anchor_base", frame.anchor_base, Base.wire(actual.anchor));
            compare("launcher_base", frame.launcher_base, Base.wire(actual.launcher));
            compare("merge_base", frame.merge_base, Base.wire(actual.merge));
        }
    }

    if (frames == 0)
    {
        stderr.writeln("no reference frames captured");
        return 1;
    }
    stderr.writeln(files, " files, ", streams.length, " streams, ", frames,
        " frames, ", mismatches, " mismatches");
    return mismatches ? 1 : 0;
}
