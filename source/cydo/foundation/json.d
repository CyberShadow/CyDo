module cydo.foundation.json;

public import ae.utils.json : JSONExtras, JSONFragment, JSONName,
	JSONOptional, JSONPartial, JSONRequired, toJson;
public import ae.utils.serialization.json : JsonOptions, JsonParser, jsonCustomDeserializer, encodeJson = toJson;
public import ae.utils.serialization.serialization : SerializerOptions,
	getSerializedName, isProtocolArray, isProtocolBoolean, isProtocolField,
	isProtocolMap, isProtocolNull, isProtocolNumeric, isProtocolString;
public import ae.utils.serialization.store : SerializedObject;

template jsonParse(T)
{
	T jsonParse(C)(C[] input)
	{
		import ae.utils.json : parse = jsonParse;
		return parse!T(input);
	}
}

void jsonParse(T, C)(C[] input, ref T result)
{
	import ae.utils.json : parse = jsonParse;
	parse(input, result);
}
