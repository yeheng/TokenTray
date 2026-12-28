#pragma once
typedef struct Engine Engine;
Engine *tm_engine_new(void);
void tm_subscribe(Engine *engine, void (*callback)(void));
char *tm_command_json(Engine *engine, const char *command, const char *key);
char *tm_subscription_json(const char *request);
char *tm_snapshot_json(Engine *engine);
char *tm_priced_snapshot_json(Engine *engine, const char *prices);
char *tm_overview_json(Engine *engine);
char *tm_session_set(Engine *engine, const char *source, const char *cookies);
char *tm_session_json(Engine *engine, const char *source);
void tm_string_free(char *value);
void tm_engine_free(Engine *engine);
#include <stdbool.h>
bool tm_valid_prices(const char *prices);
void tm_run(Engine *engine, void (*start)(void), char *(*native)(const char *request));
typedef struct { double center, top, left, right, bottom; } TrayAnchor;
bool tm_show(TrayAnchor anchor, bool toggle, void (*configure)(void *), void (*blur)(void));
void tm_hide(bool blur);
void tm_changed(void);
void tm_quit(void);
char *tm_credential_read(const char *account);
bool tm_credential_write(const char *account, const char *value);
