module cydo.protocol.fingerprint;

/// Read the fingerprint computed when compiling the core library.
pragma(inline, false)
string serverProtocolFingerprint()
{
	// Keep the generator local to this body so importing callers do not
	// instantiate its compile-time type graph.
	import cydo.protocol.typescript : protocolFingerprint;

	return protocolFingerprint;
}
