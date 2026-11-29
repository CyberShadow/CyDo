module cydo.agent.protocol_codegen;

import cydo.protocol.typescript : protocolTypeScriptModule;

void main(string[] args)
{
	import std.stdio : write, File;
	if (args.length > 1)
	{
		auto f = File(args[1], "w");
		f.write(protocolTypeScriptModule);
	}
	else
	{
		write(protocolTypeScriptModule);
	}
}
