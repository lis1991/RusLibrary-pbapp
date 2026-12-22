/*
 * inkview_stub.h — ПОДСТАВКА ТОЛЬКО ДЛЯ ПРОВЕРКИ СИНТАКСИСА НА ПК
 * (make desktop-check / gcc -fsyntax-only). На устройстве используется
 * настоящий <inkview.h> из PocketBook SDK.
 *
 * Сигнатуры скопированы с официального заголовка
 * pocketbook/SDK_6.3.0 (ветка 6.5):
 * SDK-B288/usr/arm-obreey-linux-gnueabi/sysroot/usr/local/include/inkview.h
 */
#ifndef INKVIEW_STUB_H
#define INKVIEW_STUB_H

#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <dirent.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ifont_s {
    char *name;
    char *family;
    int size;
    unsigned char aa;
    unsigned char isbold;
    unsigned char isitalic;
    unsigned char _r1;
    unsigned short charset;
    unsigned short _r2;
    int color;
    int height;
    int linespacing;
    int baseline;
    void *fdata;
} ifont;

typedef int (*iv_handler)(int type, int par1, int par2);
/* Обработчик системной клавиатуры (реальный — inkview.h 479:
 * OpenKeyboard дергается через dlsym, для desktop-check хватает типа). */
typedef void (*iv_keyboardhandler)(char *text);

/* Минимальный ibitmap (реальный — см. inkview.h 612) */
typedef struct ibitmap_s {
    unsigned short width;
    unsigned short height;
    unsigned short depth;
    unsigned short scanline;
    unsigned char data[];
} ibitmap;

/* Минимальный taskinfo (в реальном SDK полей больше — см. inkview.h) */
typedef struct subtaskinfo_s {
    int id;
    char *name;
    char *book;
    int fgindex;
    int order;
    int rsv_1s;
} subtaskinfo;

typedef struct taskinfo_s {
    int task;
    int nsubtasks;
    unsigned int flags;
    int fbshmkey;
    int fbshmsize;
    int mainpid;
    char *appname;
    ibitmap *icon;
    subtaskinfo *subtasks;
} taskinfo;

#define EVT_INIT 21
#define EVT_EXIT 22
#define EVT_SHOW 23
#define EVT_HIDE 24
#define EVT_KEYPRESS 25
#define EVT_KEYRELEASE 26
#define EVT_KEYREPEAT 28
#define EVT_POINTERUP 29
#define EVT_POINTERDOWN 30
#define EVT_POINTERMOVE 31
#define EVT_NET_CONNECTED 256
#define EVT_NET_DISCONNECTED 257
#define EVT_FOREGROUND 151
#define EVT_BACKGROUND 152

#define BLACK 0x000000
#define WHITE 0xffffff

#define ALIGN_LEFT 1
#define ALIGN_CENTER 2
#define ALIGN_RIGHT 4
#define ALIGN_FIT 8
#define VALIGN_TOP 16
#define VALIGN_MIDDLE 32
#define VALIGN_BOTTOM 64

#define NET_CONNECTED 0x0f00
#define NET_OK 0

void InkViewMain(iv_handler h);
void CloseApp();
int ScreenWidth();
int ScreenHeight();
void ClearScreen();
void FillArea(int x, int y, int w, int h, int color);
void InvertArea(int x, int y, int w, int h);
ifont *OpenFont(const char *name, int size, int aa);
void CloseFont(ifont *f);
void SetFont(const ifont *font, int color);
char *DrawTextRect(int x, int y, int w, int h, const char *s, int flags);
int TextRectHeight(int width, const char *s, int flags);
int StringWidth(const char *s);
void FullUpdate();
void FullUpdateHQ();
void PartialUpdate(int x, int y, int w, int h);
int WaitForUpdateComplete();
void ShowHourglass();
void HideHourglass();
int NetConnect(const char *name);
int NetDisconnect();
int QueryNetwork();
void WiFiPower(int on); /* включение/выключение радиомодуля Wi-Fi */
int NetMgrPing(void);   /* keep-alive Wi-Fi, FW >= 5.8 */

/* Панель/полноэкранный режим (inkview.h 612) */
typedef enum {
    PANEL_DISABLED = 0,
    PANEL_ENABLED = (1 << 1),
    PANEL_EVENT_NO_HANDLING = (1 << 2),
    PANEL_NO_FB_OFFSET = (1 << 3),
    PANEL_NO_SELF_UPDATE = (1 << 4)
} PANEL_FLAGS;
void SetPanelType(int type);
int GetPanelType();
void iv_fullscreen();
void iv_nofullscreen();

/* Диагностика задачи и ввода (inkview.h 612) */
char *iv_evttype(int type);
int GetCurrentTask();
void GetActiveTask(int *task, int *subtask);
int IsTaskActive();
int MultitaskingSupported();
int IsTouchScreenEnabled(void);
int get_keylock();
char *GetDeviceModel();
char *GetSoftwareVersion();

/* Профили (вызывается из pbdb.c через dlsym — для desktop-check хватает
 * объявления; символ есть в прошивочных libinkview.so 6.x) */
char *GetCurrentProfile(void);
taskinfo *GetTaskInfo(int task);

/* Задачи/иконка (inkview.h 612) */
int GetTaskList(int *list, int size);
int SetActiveTask(int task, int subtask);
int SetTaskParameters(int task, const char *appname, const char *name,
                      ibitmap *icon, unsigned int flags);
ibitmap *LoadBitmap(const char *filename);

#ifdef __cplusplus
}
#endif

#endif /* INKVIEW_STUB_H */
