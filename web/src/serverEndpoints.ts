export const serverPrefix = "/_";

export const serverEndpoints = {
  ws: `${serverPrefix}/ws`,
  webSocketAttempt: `${serverPrefix}/api/websocket-attempt`,
  preview: `${serverPrefix}/preview`,
  assets: `${serverPrefix}/assets`,
  authLogin: `${serverPrefix}/auth/login`,
  authStatus: `${serverPrefix}/auth/status`,
  authLogout: `${serverPrefix}/auth/logout`,
  authLogoutAll: `${serverPrefix}/auth/logout-all`,
  authSessions: `${serverPrefix}/auth/sessions`,
  authSessionRevoke: `${serverPrefix}/auth/sessions/revoke`,
  rawSource: `${serverPrefix}/api/raw-source`,
  liveFile: `${serverPrefix}/api/live-file`,
  usageHistory: `${serverPrefix}/api/usage-history`,
  usageCapacity: `${serverPrefix}/api/usage-capacity`,
  gitCommit: `${serverPrefix}/api/git-commit`,
  gitCommitFile: `${serverPrefix}/api/git-commit-file`,
  gitCommitSubjects: `${serverPrefix}/api/git-commit-subjects`,
  draftImage: `${serverPrefix}/api/draft-image`,
} as const;
