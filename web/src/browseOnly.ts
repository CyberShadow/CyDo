export const BROWSE_ONLY_REASON =
  "This project is outside configured workspaces. Add a workspace in config.yaml to start tasks or import sessions.";

/** The synthetic Other locations workspace is for browsing existing projects. */
export const workspaceAcceptsTasks = (workspace: string) => workspace !== "";
