module cydo.agent.drivers.codex.base_instructions;

import std.algorithm : canFind, min;
import std.array : appender;
import std.format : format, formattedWrite;
import std.logger : tracef, warningf;
import std.string : replace, strip;
import std.typecons : Nullable;

import ae.utils.promise : Promise, reject;
import cydo.agent.process : AgentProcess, FramingMode, SandboxInitLaunch;
import cydo.foundation.json : JSONOptional, JSONPartial, jsonParse;

private enum catalogDiagnosticPrefix = 256;

package enum interactiveWaitSentence = "Avoid performing blocking sleep or wait calls longer than 60 seconds, as they may prevent you from communicating with the user for their duration.";

package string patchAgenticBaseInstructions(string stock, string guidance)
{
	return stock.canFind(interactiveWaitSentence)
		? stock.replace(interactiveWaitSentence, guidance)
		: stock ~ "\n\n" ~ guidance;
}

@JSONPartial private struct CatalogResponse
{
	@JSONPartial static struct Model
	{
		@JSONPartial static struct Messages
		{
			@JSONOptional string instructions_template;
		}

		string slug;
		string base_instructions;
		@JSONOptional Nullable!Messages model_messages;
	}

	Model[] models;
}

package final class CodexModelCatalog
{
	private CatalogResponse.Model[string] models;
	private string[string] patched;

	this(string json)
	{
		foreach (model; jsonParse!CatalogResponse(json).models)
			models[model.slug] = model;
	}

	string agenticBaseInstructions(string slug, string guidance)
	{
		if (auto cached = slug in patched)
			return *cached;

		string text;
		if (auto model = slug in models)
		{
			const templateText = model.model_messages.isNull
				? null : model.model_messages.get.instructions_template;
			if (templateText !is null && templateText != model.base_instructions)
				warningf("Codex model %s has an instructions template different from base_instructions", slug);
			else
			{
				if (!model.base_instructions.canFind(interactiveWaitSentence))
					warningf("Codex model %s has no stock wait-limit sentence; appending guidance", slug);
				text = patchAgenticBaseInstructions(model.base_instructions, guidance);
			}
		}
		else
			warningf("Codex model %s is missing from the model catalog", slug);

		return patched[slug] = text;
	}
}

private string escapeCatalogDiagnostic(string text)
{
	auto escaped = appender!string();
	foreach (ubyte byteValue; cast(const(ubyte)[]) text)
	{
		if (byteValue >= 0x20 && byteValue <= 0x7E)
			escaped.put(cast(char) byteValue);
		else
			escaped.formattedWrite("\\x%02X", cast(uint) byteValue);
	}
	return escaped.data;
}

package Promise!CodexModelCatalog runCodexModelCatalog(SandboxInitLaunch launch)
{
	AgentProcess proc;
	try
		proc = new AgentProcess(launch, noStdin: true, mode: FramingMode.raw, logName: "codex-models",
			traceMessages: false);
	catch (Exception e)
		return reject!CodexModelCatalog(new Exception("Failed to spawn codex debug models: " ~ e.msg));

	auto promise = new Promise!CodexModelCatalog;
	string stdoutText;
	string stderrText;
	proc.onStdoutLine = (string chunk) { stdoutText ~= chunk; };
	proc.onStderrLine = (string line) { stderrText ~= line ~ "\n"; };
	proc.onExit = (int status) {
		tracef("codex debug models exit: status=%d stdout=%d bytes stderr=%d bytes",
			status, stdoutText.length, stderrText.length);
		if (status != 0)
		{
			promise.reject(new Exception(format("codex debug models exited with status %d: %s",
				status, stderrText.strip())));
			return;
		}

		try
			promise.fulfill(new CodexModelCatalog(stdoutText));
		catch (Exception e)
		{
			warningf("codex debug models output did not parse (%d bytes): %s; output starts: %s",
				stdoutText.length, escapeCatalogDiagnostic(e.msg),
				escapeCatalogDiagnostic(stdoutText[0 .. min($, catalogDiagnosticPrefix)]));
			promise.reject(e);
		}
	};
	return promise;
}
