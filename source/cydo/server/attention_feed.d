module cydo.server.attention_feed;

import std.string : representation;

import cydo.foundation.client : Client;
import ae.sys.data : Data;
import cydo.foundation.json : toJson;

import cydo.protocol : AttentionSnapshotMessage;
import cydo.web.client_hub : ClientHub;

package(cydo):

void openAttentionFeed(ClientHub hub, Client ws, int[] tids)
{
	hub.sendAttentionTo(ws, Data(toJson(AttentionSnapshotMessage("attention_snapshot", tids)).representation));
	hub.addAttention(ws);
}
