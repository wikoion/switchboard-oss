// The core's share calls (core/src/share.rs), from switchboard_core.framework,
// which the app embeds and this extension links. Each takes and returns JSON;
// free every answer with sb_share_free. They block: call them off the main
// thread.
char *sb_share_chats(const char *request);
char *sb_share_send(const char *request);
void sb_share_free(char *answer);
