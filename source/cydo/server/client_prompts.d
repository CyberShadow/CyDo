module cydo.server.client_prompts;

import ae.sys.data : Data;
import std.string : representation;
import cydo.domain.tasks.model : PendingPermission, permissionPromptMessage;
import cydo.foundation.json : toJson;
import cydo.protocol : AgentDialogMessage, AskQuestion, AskUserQuestionClearedMessage, AskUserQuestionDraft, AskUserQuestionMessage,
	PermissionPromptClearedMessage, PermissionPromptTimeoutCancelledMessage;
import cydo.web.client_hub : ClientHub;

package(cydo.server) final class ClientPrompts
{
	private ClientHub clientHub;

	this(ClientHub clientHub)
	{
		this.clientHub = clientHub;
	}

	void sendAskUserQuestionPrompt(int tid, AskQuestion[] questions,
		string toolUseId, AskUserQuestionDraft draft)
	{
		clientHub.sendToSubscribed(tid, Data(toJson(
			AskUserQuestionMessage("ask_user_question", tid,
				toolUseId, questions, draft)).representation));
	}
	void clearAskUserQuestionPrompt(int tid)
	{
		clientHub.sendToSubscribed(tid, Data(toJson(
			AskUserQuestionClearedMessage(tid: tid)).representation));
	}
	void sendPermissionPrompt(int tid, const PendingPermission pending)
	{
		clientHub.sendToSubscribed(tid, Data(toJson(
			permissionPromptMessage(tid, pending)).representation));
	}
	void notifyPermissionPromptTimeoutCancelled(int tid, string toolUseId)
	{
		clientHub.sendToSubscribed(tid, Data(toJson(PermissionPromptTimeoutCancelledMessage(
			"permission_prompt_timeout_cancelled", tid, toolUseId)).representation));
	}
	void clearPermissionPrompt(int tid)
	{
		clientHub.sendToSubscribed(tid, Data(toJson(
			PermissionPromptClearedMessage(tid: tid)).representation));
	}

	void sendAgentDialog(AgentDialogMessage message)
	{
		clientHub.sendToSubscribed(message.tid, Data(toJson(message).representation));
	}
}
