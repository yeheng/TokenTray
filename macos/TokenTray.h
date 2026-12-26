#pragma once
typedef struct Engine Engine;
Engine *tm_engine_new(void);
void tm_subscribe(Engine *engine, void (*callback)(void));
char *tm_command_json(Engine *engine, const char *command, const char *key);
char *tm_subscription_json(const char *request);
char *tm_snapshot_json(Engine *engine);
char *tm_overview_json(Engine *engine);
char *tm_session_set(Engine *engine, const char *source, const char *cookies);
char *tm_session_json(Engine *engine, const char *source);
void tm_string_free(char *value);
void tm_engine_free(Engine *engine);
