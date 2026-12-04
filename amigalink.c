/*
 * AmigaLink 1.0 - serial file server for Workbench (AmigaOS 2.0+)
 *
 * Shares one folder over serial.device (null-modem cable) to the macOS
 * AmigaLink client. Protocol: see ../README.md
 *
 * Build (bebbo m68k-amigaos-gcc):  make
 */

#include <exec/types.h>
#include <utility/tagitem.h>
#include <graphics/displayinfo.h>
#include <exec/memory.h>
#include <exec/io.h>
#include <devices/serial.h>
#include <devices/timer.h>
#include <dos/dos.h>
#include <dos/dosextens.h>
#include <intuition/intuition.h>
#include <intuition/intuitionbase.h>
#include <intuition/screens.h>
#include <libraries/gadtools.h>
#include <libraries/asl.h>
#include <proto/exec.h>
#include <proto/dos.h>
#include <proto/intuition.h>
#include <proto/gadtools.h>
#include <proto/asl.h>
#include <string.h>
#include <stdio.h>

struct IntuitionBase *IntuitionBase;
struct Library       *GadToolsBase;
struct Library       *AslBase;

#define VERSION_STR  "AmigaLink 1.0"
#define PROTO_VER    3
#define ESC          0x7D   /* wire escaping: control bytes are sent as ESC, byte^0x20 */
#define NEEDESC(b)   ((b) < 0x20 || (b) == ESC || (b) == 0x7F)
#define MAXPAY       4608
#define MAXDATA      4096
#define HDR          8
#define ERR_BADREQ   20000L
#define PREFS_FILE   "ENVARC:AmigaLink.prefs"
#define PREFS_MAGIC  0x414C4B31UL

enum { PCMD_HELLO = 1, PCMD_LIST, PCMD_READ, PCMD_WRITE, PCMD_DELETE,
       PCMD_MKDIR, PCMD_SETDATE, PCMD_CLOSE };
#define R_OK   0x80
#define R_ERR  0x81

/* ------------------------------------------------------------------ */
/* Configuration                                                       */
/* ------------------------------------------------------------------ */
struct Config {
    ULONG magic;
    char  device[40];
    LONG  unit;
    LONG  baud, parity, stop, flow;
    char  folder[256];
};
static struct Config cfg;
static char rootPath[256];

static const ULONG bauds[] = { 2400, 4800, 9600, 19200, 38400, 57600, 115200 };
static STRPTR baudLabels[]   = { "2400","4800","9600","19200","38400","57600","115200",NULL };
static STRPTR parityLabels[] = { "None","Even","Odd",NULL };
static STRPTR stopLabels[]   = { "1","2",NULL };
static STRPTR flowLabels[]   = { "None","RTS/CTS",NULL };

static void DefaultConfig(void)
{
    memset(&cfg, 0, sizeof cfg);
    cfg.magic = PREFS_MAGIC;
    strcpy(cfg.device, "serial.device");
    cfg.baud = 2;                       /* 9600 */
    strcpy(cfg.folder, "RAM:");
}

static void LoadPrefs(void)
{
    struct Config t;
    BPTR f;
    DefaultConfig();
    f = Open(PREFS_FILE, MODE_OLDFILE);
    if (f) {
        if (Read(f, &t, sizeof t) == sizeof t && t.magic == PREFS_MAGIC &&
            t.baud >= 0 && t.baud < 7 && t.parity >= 0 && t.parity < 3 &&
            t.stop >= 0 && t.stop < 2 && t.flow >= 0 && t.flow < 2) {
            t.device[39] = 0; t.folder[255] = 0;
            cfg = t;
        }
        Close(f);
    }
}

static void SavePrefs(void)
{
    BPTR f = Open(PREFS_FILE, MODE_NEWFILE);
    if (f) { Write(f, &cfg, sizeof cfg); Close(f); }
}

/* ------------------------------------------------------------------ */
/* Helpers                                                             */
/* ------------------------------------------------------------------ */
static void PutU32(UBYTE *p, ULONG v)
{ p[0]=(UBYTE)(v>>24); p[1]=(UBYTE)(v>>16); p[2]=(UBYTE)(v>>8); p[3]=(UBYTE)v; }
static ULONG GetU32(const UBYTE *p)
{ return ((ULONG)p[0]<<24)|((ULONG)p[1]<<16)|((ULONG)p[2]<<8)|p[3]; }
static ULONG GetU16(const UBYTE *p)
{ return ((ULONG)p[0]<<8)|p[1]; }

static UWORD crcTab[256];
static void InitCrc(void)
{
    int i, j; UWORD c;
    for (i = 0; i < 256; i++) {
        c = (UWORD)(i << 8);
        for (j = 0; j < 8; j++) c = (c & 0x8000) ? (UWORD)((c << 1) ^ 0x1021) : (UWORD)(c << 1);
        crcTab[i] = c;
    }
}
static UWORD Crc(UWORD crc, UBYTE b)
{ return (UWORD)((crc << 8) ^ crcTab[((crc >> 8) ^ b) & 0xFF]); }

static ULONG DsToSecs(struct DateStamp *d)
{ return (ULONG)d->ds_Days * 86400UL + (ULONG)d->ds_Minute * 60UL + (ULONG)d->ds_Tick / 50UL; }

/* ------------------------------------------------------------------ */
/* GUI globals                                                         */
/* ------------------------------------------------------------------ */
enum { ID_DEVICE = 1, ID_UNIT, ID_BAUD, ID_PARITY, ID_STOP, ID_FLOW,
       ID_FOLDER, ID_PICK, ID_START, ID_STOPBTN, ID_STATUS, ID_ACT };

static struct Screen *scr;
static struct Window *win;
static APTR vi;
static struct Gadget *glist;
static struct Gadget *gDevice, *gUnit, *gBaud, *gParity, *gStopBits, *gFlow,
                     *gFolder, *gPick, *gStart, *gStopBtn, *gStatus, *gAct;
static char statusBuf[96] = "Stopped";
static char actBuf[96]    = "";
static char lastRel[256];
static ULONG uiSecs;
static BOOL running;
static struct TextAttr topaz8 = { (STRPTR)"topaz.font", 8, 0, 0 };

static void SetStatus(const char *s)
{
    strncpy(statusBuf, s, sizeof statusBuf - 1);
    statusBuf[sizeof statusBuf - 1] = 0;
    if (win) GT_SetGadgetAttrs(gStatus, win, NULL, GTTX_Text, (ULONG)statusBuf, TAG_END);
}

/* ------------------------------------------------------------------ */
/* Serial                                                              */
/* ------------------------------------------------------------------ */
static struct MsgPort *rdPort, *wrPort;
static struct IOExtSer *rdIO, *wrIO;
static BOOL serOpen;
static ULONG rbufActual;
static ULONG rxFrameMax = 384;   /* largest request frame (wire bytes) advertised to the Mac */
static struct MsgPort *tmPort;
static struct timerequest *tmIO;
static BOOL tmOpen, tmPending;

/* The serial buffer is polled from a timer instead of waiting on an async
 * read: some drivers do not complete a pending read for bytes that are
 * already buffered, which stranded the last bytes of a frame. */
static void ArmTimer(void)
{
    tmIO->tr_node.io_Command = TR_ADDREQUEST;
    tmIO->tr_time.tv_secs  = 0;
    tmIO->tr_time.tv_micro = 20000;      /* 20 ms */
    SendIO((struct IORequest *)tmIO);
    tmPending = TRUE;
}

static void CloseCached(void);

static void CloseSerial(void)
{
    if (tmPending) {
        AbortIO((struct IORequest *)tmIO);
        WaitIO((struct IORequest *)tmIO);
        tmPending = FALSE;
    }
    if (tmOpen) { CloseDevice((struct IORequest *)tmIO); tmOpen = FALSE; }
    if (tmIO)   { DeleteIORequest((struct IORequest *)tmIO); tmIO = NULL; }
    if (tmPort) { DeleteMsgPort(tmPort); tmPort = NULL; }
    CloseCached();
    if (serOpen) { CloseDevice((struct IORequest *)rdIO); serOpen = FALSE; }
    if (rdIO)   { DeleteIORequest((struct IORequest *)rdIO); rdIO = NULL; }
    if (wrIO)   { DeleteIORequest((struct IORequest *)wrIO); wrIO = NULL; }
    if (rdPort) { DeleteMsgPort(rdPort); rdPort = NULL; }
    if (wrPort) { DeleteMsgPort(wrPort); wrPort = NULL; }
}

static char serErr[64];

static const char *OpenSerial(void)
{
    ULONG flags;
    LONG err = 0;
    int attempt;
    rdPort = CreateMsgPort();
    wrPort = CreateMsgPort();
    if (!rdPort || !wrPort) return "Out of memory";
    rdIO = (struct IOExtSer *)CreateIORequest(rdPort, sizeof(struct IOExtSer));
    wrIO = (struct IOExtSer *)CreateIORequest(wrPort, sizeof(struct IOExtSer));
    if (!rdIO || !wrIO) return "Out of memory";

    flags = SERF_XDISABLED;
    if (cfg.parity)     flags |= SERF_PARTY_ON;
    if (cfg.parity == 2) flags |= SERF_PARTY_ODD;
    if (cfg.flow)       flags |= SERF_7WIRE;

    rdIO->io_SerFlags = (UBYTE)flags;
    if (OpenDevice((STRPTR)cfg.device, cfg.unit, (struct IORequest *)rdIO, 0))
        return "Cannot open serial device (in use?)";
    serOpen = TRUE;

    /* Start from the device's own defaults (filled in by OpenDevice) and only
     * change what we need; a zeroed IOExtSer is rejected by some drivers. */
    for (attempt = 0; attempt < 2; attempt++) {
        struct MsgPort *rp = wrIO->IOSer.io_Message.mn_ReplyPort;
        CopyMem(rdIO, wrIO, sizeof(struct IOExtSer));
        wrIO->IOSer.io_Message.mn_ReplyPort = rp;
        wrIO->io_SerFlags = (UBYTE)flags;
        wrIO->io_Baud     = bauds[cfg.baud];
        wrIO->io_ReadLen  = 8;
        wrIO->io_WriteLen = 8;
        wrIO->io_StopBits = cfg.stop ? 2 : 1;
        if (attempt == 0) wrIO->io_RBufLen = 8192;   /* retry keeps driver default */
        wrIO->IOSer.io_Command = SDCMD_SETPARAMS;
        err = DoIO((struct IORequest *)wrIO);
        if (!err) break;
    }
    if (err) {
        sprintf(serErr, "Serial params rejected (error %ld)", (long)err);
        return serErr;
    }
    rbufActual = wrIO->io_RBufLen;
    /* advertise half of the receive buffer we really got, between 256 and 2048 bytes */
    rxFrameMax = rbufActual / 2;
    if (rxFrameMax > 2048) rxFrameMax = 2048;
    if (rxFrameMax < 256)  rxFrameMax = 256;

    tmPort = CreateMsgPort();
    if (tmPort) tmIO = (struct timerequest *)CreateIORequest(tmPort, sizeof(struct timerequest));
    if (!tmIO || OpenDevice((STRPTR)"timer.device", UNIT_VBLANK, (struct IORequest *)tmIO, 0))
        return "Cannot open timer.device";
    tmOpen = TRUE;
    return NULL;
}

/* ------------------------------------------------------------------ */
/* Frame transmit                                                      */
/* ------------------------------------------------------------------ */
static UBYTE rxBuf[MAXPAY];
static UBYTE txBuf[HDR + MAXPAY + 2];
static UBYTE wireBuf[2 + 2 * (HDR + MAXPAY + 2)];
static ULONG txLen;
static int   lastSeq = -1;

static void Transmit(void)
{
    wrIO->IOSer.io_Command = CMD_WRITE;
    wrIO->IOSer.io_Data    = (APTR)wireBuf;
    wrIO->IOSer.io_Length  = txLen;
    DoIO((struct IORequest *)wrIO);
}

static void SendFrame(UBYTE seq, UBYTE cmd, ULONG plen)
{
    UWORD crc = 0xFFFF; ULONG i;
    txBuf[0] = 0xAA; txBuf[1] = 0x55; txBuf[2] = seq; txBuf[3] = cmd;
    PutU32(txBuf + 4, plen);
    for (i = 2; i < HDR + plen; i++) crc = Crc(crc, txBuf[i]);
    txBuf[HDR + plen]     = (UBYTE)(crc >> 8);
    txBuf[HDR + plen + 1] = (UBYTE)crc;
    {   /* escape everything after the two sync bytes */
        ULONG o = 0, total = HDR + plen + 2;
        wireBuf[o++] = 0xAA; wireBuf[o++] = 0x55;
        for (i = 2; i < total; i++) {
            UBYTE b = txBuf[i];
            if (NEEDESC(b)) { wireBuf[o++] = ESC; wireBuf[o++] = (UBYTE)(b ^ 0x20); }
            else wireBuf[o++] = b;
        }
        txLen = o;
    }
    Transmit();
}

/* ------------------------------------------------------------------ */
/* File access                                                         */
/* ------------------------------------------------------------------ */
static BPTR  cFH;
static char  cPath[300];
static BOOL  cWrite;
static ULONG cPos;

static void CloseCached(void)
{
    if (cFH) { Close(cFH); cFH = 0; }
}

static BOOL GetFile(const char *path, BOOL write, BOOL truncate)
{
    if (!truncate && cFH && cWrite == write && !strcmp(cPath, path)) return TRUE;
    CloseCached();
    cFH = Open((STRPTR)path, truncate ? MODE_NEWFILE : MODE_OLDFILE);
    if (!cFH) return FALSE;
    strcpy(cPath, path); cWrite = write; cPos = 0;
    return TRUE;
}

/* Maps a relative "a/b/c" path (from the Mac) onto the shared folder.
 * Rejects ':' and empty path components (which would mean "parent"). */
static BOOL BuildPath(const UBYTE *rel, ULONG n, char *out, ULONG outSize, BOOL allowEmpty)
{
    ULONG i, rl = strlen(rootPath);
    if (n == 0 && !allowEmpty) return FALSE;
    if (n > 255 || rl + n + 2 > outSize) return FALSE;
    for (i = 0; i < n; i++) {
        if (rel[i] == ':' || rel[i] == 0) return FALSE;
        if (rel[i] == '/' && (i == 0 || i == n - 1 || rel[i-1] == '/')) return FALSE;
    }
    strcpy(out, rootPath);
    if (n) {
        if (rl && out[rl-1] != ':' && out[rl-1] != '/') strcat(out, "/");
        rl = strlen(out);
        memcpy(out + rl, rel, n);
        out[rl + n] = 0;
        memcpy(lastRel, rel, n); lastRel[n] = 0;
    }
    return TRUE;
}

/* ------------------------------------------------------------------ */
/* Command handlers. Return 0 or an error code; reply goes to out and *olen */
/* ------------------------------------------------------------------ */
static LONG DoHello(UBYTE *out, ULONG *olen)
{
    ULONG n = strlen(rootPath);
    CloseCached();
    out[0] = PROTO_VER;
    out[1] = (UBYTE)(rxFrameMax >> 8);     /* max request frame size */
    out[2] = (UBYTE)rxFrameMax;
    memcpy(out + 3, rootPath, n);
    *olen = 3 + n;
    return 0;
}

static LONG DoList(UBYTE *p, ULONG len, UBYTE *out, ULONG *olen)
{
    char path[300];
    struct FileInfoBlock *fib;
    BPTR lock;
    ULONG start, idx = 0, count = 0, pos = 3, nlen;
    BOOL more = FALSE, finished = FALSE;
    LONG err = 0;

    if (len < 4) return ERR_BADREQ;
    start = GetU32(p);
    if (!BuildPath(p + 4, len - 4, path, sizeof path, TRUE)) return ERR_BADREQ;
    CloseCached();

    lock = Lock((STRPTR)path, SHARED_LOCK);
    if (!lock) return IoErr();
    fib = (struct FileInfoBlock *)AllocDosObject(DOS_FIB, NULL);
    if (!fib) { UnLock(lock); return ERROR_NO_FREE_STORE; }

    if (!Examine(lock, fib) || fib->fib_DirEntryType < 0) {
        err = IoErr(); if (!err) err = ERROR_OBJECT_WRONG_TYPE;
    } else {
        while (ExNext(lock, fib)) {
            if (idx++ < start) continue;
            nlen = strlen((char *)fib->fib_FileName);
            if (pos + 10 + nlen > MAXDATA - 64) { more = TRUE; break; }
            out[pos]   = (fib->fib_DirEntryType > 0) ? 1 : 0;
            PutU32(out + pos + 1, (ULONG)fib->fib_Size);
            PutU32(out + pos + 5, DsToSecs(&fib->fib_Date));
            out[pos + 9] = (UBYTE)nlen;
            memcpy(out + pos + 10, fib->fib_FileName, nlen);
            pos += 10 + nlen;
            count++;
        }
        finished = !more;
        if (finished && IoErr() != ERROR_NO_MORE_ENTRIES) err = IoErr();
    }
    FreeDosObject(DOS_FIB, fib);
    UnLock(lock);
    if (err) return err;
    out[0] = more ? 1 : 0;
    out[1] = (UBYTE)(count >> 8);
    out[2] = (UBYTE)count;
    *olen = pos;
    return 0;
}

static LONG DoRead(UBYTE *p, ULONG len, UBYTE *out, ULONG *olen)
{
    char path[300]; ULONG off, want, pl; LONG n, e;
    if (len < 8) return ERR_BADREQ;
    off = GetU32(p); want = GetU16(p + 4); pl = GetU16(p + 6);
    if (8 + pl > len || want > MAXDATA) return ERR_BADREQ;
    if (!BuildPath(p + 8, pl, path, sizeof path, FALSE)) return ERR_BADREQ;
    if (!GetFile(path, FALSE, FALSE)) return IoErr();
    if (off != cPos) {
        if (Seek(cFH, (LONG)off, OFFSET_BEGINNING) < 0) { e = IoErr(); CloseCached(); return e; }
    }
    n = Read(cFH, out, (LONG)want);
    if (n < 0) { e = IoErr(); CloseCached(); return e; }
    cPos = off + n;
    *olen = (ULONG)n;
    return 0;
}

static LONG DoWrite(UBYTE *p, ULONG len)
{
    char path[300]; ULONG off, pl, dl; LONG n, e;
    if (len < 6) return ERR_BADREQ;
    off = GetU32(p); pl = GetU16(p + 4);
    if (6 + pl > len) return ERR_BADREQ;
    if (!BuildPath(p + 6, pl, path, sizeof path, FALSE)) return ERR_BADREQ;
    dl = len - 6 - pl;
    if (!GetFile(path, TRUE, off == 0)) return IoErr();
    if (off != cPos) {
        if (Seek(cFH, (LONG)off, OFFSET_BEGINNING) < 0) { e = IoErr(); CloseCached(); return e; }
    }
    if (dl) {
        n = Write(cFH, p + 6 + pl, (LONG)dl);
        if (n != (LONG)dl) {
            e = IoErr(); if (!e) e = ERROR_DISK_FULL;
            CloseCached(); return e;
        }
    }
    cPos = off + dl;
    return 0;
}

static LONG DoDelete(UBYTE *p, ULONG len)
{
    char path[300];
    if (!BuildPath(p, len, path, sizeof path, FALSE)) return ERR_BADREQ;
    CloseCached();
    SetProtection((STRPTR)path, 0);
    if (!DeleteFile((STRPTR)path)) return IoErr();
    return 0;
}

static LONG DoMkdir(UBYTE *p, ULONG len)
{
    char path[300]; BPTR l;
    if (!BuildPath(p, len, path, sizeof path, FALSE)) return ERR_BADREQ;
    l = CreateDir((STRPTR)path);
    if (!l) return IoErr();
    UnLock(l);
    return 0;
}

static LONG DoSetDate(UBYTE *p, ULONG len)
{
    char path[300]; struct DateStamp ds; ULONG secs, r;
    if (len < 4) return ERR_BADREQ;
    secs = GetU32(p);
    if (!BuildPath(p + 4, len - 4, path, sizeof path, FALSE)) return ERR_BADREQ;
    CloseCached();
    ds.ds_Days   = secs / 86400UL; r = secs % 86400UL;
    ds.ds_Minute = r / 60UL;
    ds.ds_Tick   = (r % 60UL) * 50UL;
    if (!SetFileDate((STRPTR)path, &ds)) return IoErr();
    return 0;
}

static const char *cmdNames[] = { "?","HELLO","LIST","READ","WRITE","DELETE","MKDIR","SETDATE","CLOSE" };

static void ShowActivity(UBYTE cmd, LONG err)
{
    ULONG s, m;
    if ((cmd == PCMD_READ || cmd == PCMD_WRITE) && !err) {
        CurrentTime(&s, &m);
        if (s == uiSecs) return;
        uiSecs = s;
    }
    sprintf(actBuf, "%s %.24s%s", cmd <= PCMD_CLOSE ? cmdNames[cmd] : "?", lastRel, err ? " - ERROR" : "");
    if (win) GT_SetGadgetAttrs(gAct, win, NULL, GTTX_Text, (ULONG)actBuf, TAG_END);
}

static void ShowRxError(const char *what, ULONG got, ULONG want)
{
    sprintf(actBuf, "%s (%lu/%lu)", what, (unsigned long)got, (unsigned long)want);
    if (win) GT_SetGadgetAttrs(gAct, win, NULL, GTTX_Text, (ULONG)actBuf, TAG_END);
}

static void HandleFrame(UBYTE seq, UBYTE cmd, UBYTE *p, ULONG len)
{
    UBYTE *out = txBuf + HDR;
    ULONG olen = 0;
    LONG err = 0;

    /* Retransmitted request: resend cached reply instead of re-executing. */
    if (cmd != PCMD_HELLO && (int)seq == lastSeq) { Transmit(); return; }

    lastRel[0] = 0;
    switch (cmd) {
        case PCMD_HELLO:   err = DoHello(out, &olen); break;
        case PCMD_LIST:    err = DoList(p, len, out, &olen); break;
        case PCMD_READ:    err = DoRead(p, len, out, &olen); break;
        case PCMD_WRITE:   err = DoWrite(p, len); break;
        case PCMD_DELETE:  err = DoDelete(p, len); break;
        case PCMD_MKDIR:   err = DoMkdir(p, len); break;
        case PCMD_SETDATE: err = DoSetDate(p, len); break;
        case PCMD_CLOSE:   CloseCached(); break;
        default:          err = ERR_BADREQ; break;
    }

    if (err) {
        PutU32(out, (ULONG)err);
        if (err == ERR_BADREQ) strcpy((char *)out + 4, "Bad request");
        else Fault(err, NULL, (STRPTR)(out + 4), 200);
        olen = 4 + strlen((char *)out + 4);
        SendFrame(seq, R_ERR, olen);
    } else {
        SendFrame(seq, R_OK, olen);
    }
    lastSeq = (cmd == PCMD_HELLO) ? -1 : (int)seq;
    ShowActivity(cmd, err);
}

/* ------------------------------------------------------------------ */
/* Frame parser                                                        */
/* ------------------------------------------------------------------ */
static int   pState;
static UBYTE pSeq, pCmd;
static ULONG pLen, pPos;
static UWORD pCrc, pRxCrc;
static ULONG lastSecs;
static BOOL  pEsc;

static void Feed(UBYTE b)
{
    if (pState < 2) pEsc = FALSE;
    else if (pEsc) { b ^= 0x20; pEsc = FALSE; }
    else if (b == ESC) { pEsc = TRUE; return; }

    switch (pState) {
    case 0: if (b == 0xAA) pState = 1; break;
    case 1: pState = (b == 0x55) ? 2 : (b == 0xAA ? 1 : 0); break;
    case 2: pSeq = b; pCrc = Crc(0xFFFF, b); pState = 3; break;
    case 3: pCmd = b; pCrc = Crc(pCrc, b); pLen = 0; pPos = 0; pState = 4; break;
    case 4: case 5: case 6: case 7:
        pLen = (pLen << 8) | b; pCrc = Crc(pCrc, b); pState++;
        if (pState == 8) {
            if (pLen > MAXPAY) pState = 0;
            else if (pLen == 0) pState = 9;
        }
        break;
    case 8:
        rxBuf[pPos++] = b; pCrc = Crc(pCrc, b);
        if (pPos >= pLen) pState = 9;
        break;
    case 9:  pRxCrc = (UWORD)(b << 8); pState = 10; break;
    case 10:
        pRxCrc |= b; pState = 0;
        if (pRxCrc == pCrc) HandleFrame(pSeq, pCmd, rxBuf, pLen);
        else ShowRxError("RX bad CRC", pLen, pLen);
        break;
    }
}

static void PumpSerial(void)
{
    UBYTE tmp[256]; ULONG n, i, s, m;

    while (GetMsg(tmPort)) {
        tmPending = FALSE;
        CurrentTime(&s, &m);
        for (;;) {
            wrIO->IOSer.io_Command = SDCMD_QUERY;
            DoIO((struct IORequest *)wrIO);
            n = wrIO->IOSer.io_Actual;
            if (n == 0) break;
            if (n > sizeof tmp) n = sizeof tmp;
            wrIO->IOSer.io_Command = CMD_READ;
            wrIO->IOSer.io_Data    = (APTR)tmp;
            wrIO->IOSer.io_Length  = n;
            DoIO((struct IORequest *)wrIO);
            lastSecs = s;
            for (i = 0; i < n; i++) Feed(tmp[i]);
        }
        if (pState != 0 && s - lastSecs > 1) {      /* partial frame, nothing more coming */
            ShowRxError("RX stalled, dropped", pPos, pLen);
            pState = 0;
        }
        if (serOpen) ArmTimer();
    }
}

/* ------------------------------------------------------------------ */
/* GUI                                                                 */
/* ------------------------------------------------------------------ */
static void SetGuiRunning(BOOL on)
{
    struct Gadget *g[] = { gDevice, gUnit, gBaud, gParity, gStopBits, gFlow, gFolder, gPick, gStart };
    int i;
    for (i = 0; i < 9; i++)
        GT_SetGadgetAttrs(g[i], win, NULL, GA_Disabled, on, TAG_END);
    GT_SetGadgetAttrs(gStopBtn, win, NULL, GA_Disabled, !on, TAG_END);
}

static void DoStart(void)
{
    BPTR l; struct FileInfoBlock *fib; BOOL ok = FALSE; const char *e;
    char msg[96];

    strncpy(cfg.device, (char *)((struct StringInfo *)gDevice->SpecialInfo)->Buffer, 39);
    cfg.device[39] = 0;
    cfg.unit = ((struct StringInfo *)gUnit->SpecialInfo)->LongInt;
    strncpy(cfg.folder, (char *)((struct StringInfo *)gFolder->SpecialInfo)->Buffer, 255);
    cfg.folder[255] = 0;

    if (!cfg.folder[0]) { SetStatus("Choose a folder first"); return; }
    l = Lock((STRPTR)cfg.folder, SHARED_LOCK);
    if (l) {
        fib = (struct FileInfoBlock *)AllocDosObject(DOS_FIB, NULL);
        if (fib) {
            if (Examine(l, fib) && fib->fib_DirEntryType > 0) ok = TRUE;
            FreeDosObject(DOS_FIB, fib);
        }
        UnLock(l);
    }
    if (!ok) { SetStatus("Folder not found"); return; }

    e = OpenSerial();
    if (e) { CloseSerial(); SetStatus(e); return; }

    strcpy(rootPath, cfg.folder);
    SavePrefs();
    pState = 0; lastSeq = -1;
    ArmTimer();
    running = TRUE;
    SetGuiRunning(TRUE);
    sprintf(msg, "Serving %lu baud, max frame %lu", (unsigned long)bauds[cfg.baud], (unsigned long)rxFrameMax);
    SetStatus(msg);
}

static void DoStop(void)
{
    CloseSerial();
    running = FALSE;
    SetGuiRunning(FALSE);
    SetStatus("Stopped");
}

static void PickFolder(void)
{
    struct FileRequester *fr;
    char buf[256];
    strncpy(buf, (char *)((struct StringInfo *)gFolder->SpecialInfo)->Buffer, 255);
    buf[255] = 0;
    fr = (struct FileRequester *)AllocAslRequestTags(ASL_FileRequest,
            ASLFR_Window, (ULONG)win,
            ASLFR_TitleText, (ULONG)"Select folder to share",
            ASLFR_DrawersOnly, TRUE,
            ASLFR_InitialDrawer, (ULONG)buf,
            TAG_END);
    if (fr) {
        if (AslRequest(fr, NULL) && fr->fr_Drawer && fr->fr_Drawer[0])
            GT_SetGadgetAttrs(gFolder, win, NULL, GTST_String, (ULONG)fr->fr_Drawer, TAG_END);
        FreeAslRequest(fr);
    }
}

#define GW 340
static BOOL BuildGUI(void)
{
    struct NewGadget ng;
    struct Gadget *g;
    WORD x0, y;

    scr = LockPubScreen(NULL);
    if (!scr) return FALSE;
    vi = GetVisualInfo(scr, TAG_END);
    if (!vi) return FALSE;

    x0 = scr->WBorLeft + 120;
    y  = scr->WBorTop + scr->Font->ta_YSize + 1 + 6;

    g = CreateContext(&glist);
    memset(&ng, 0, sizeof ng);
    ng.ng_TextAttr = &topaz8; ng.ng_VisualInfo = vi; ng.ng_Height = 14;
    ng.ng_LeftEdge = x0; ng.ng_Width = GW; ng.ng_Flags = PLACETEXT_LEFT;

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Device:"; ng.ng_GadgetID = ID_DEVICE; y += 18;
    gDevice = g = CreateGadget(STRING_KIND, g, &ng, GTST_String, (ULONG)cfg.device, GTST_MaxChars, 39, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Unit:"; ng.ng_GadgetID = ID_UNIT; y += 18;
    gUnit = g = CreateGadget(INTEGER_KIND, g, &ng, GTIN_Number, cfg.unit, GTIN_MaxChars, 3, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Baud rate:"; ng.ng_GadgetID = ID_BAUD; y += 18;
    gBaud = g = CreateGadget(CYCLE_KIND, g, &ng, GTCY_Labels, (ULONG)baudLabels, GTCY_Active, cfg.baud, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Parity:"; ng.ng_GadgetID = ID_PARITY; y += 18;
    gParity = g = CreateGadget(CYCLE_KIND, g, &ng, GTCY_Labels, (ULONG)parityLabels, GTCY_Active, cfg.parity, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Stop bits:"; ng.ng_GadgetID = ID_STOP; y += 18;
    gStopBits = g = CreateGadget(CYCLE_KIND, g, &ng, GTCY_Labels, (ULONG)stopLabels, GTCY_Active, cfg.stop, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Flow control:"; ng.ng_GadgetID = ID_FLOW; y += 18;
    gFlow = g = CreateGadget(CYCLE_KIND, g, &ng, GTCY_Labels, (ULONG)flowLabels, GTCY_Active, cfg.flow, TAG_END);

    ng.ng_TopEdge = y; ng.ng_Width = GW - 28; ng.ng_GadgetText = (STRPTR)"Folder:"; ng.ng_GadgetID = ID_FOLDER;
    gFolder = g = CreateGadget(STRING_KIND, g, &ng, GTST_String, (ULONG)cfg.folder, GTST_MaxChars, 255, TAG_END);

    ng.ng_LeftEdge = x0 + GW - 26; ng.ng_Width = 26; ng.ng_GadgetText = (STRPTR)"..."; ng.ng_GadgetID = ID_PICK;
    ng.ng_Flags = PLACETEXT_IN; y += 22;
    gPick = g = CreateGadget(BUTTON_KIND, g, &ng, TAG_END);

    ng.ng_LeftEdge = x0; ng.ng_TopEdge = y; ng.ng_Width = 130; ng.ng_Height = 16;
    ng.ng_GadgetText = (STRPTR)"Start"; ng.ng_GadgetID = ID_START;
    gStart = g = CreateGadget(BUTTON_KIND, g, &ng, TAG_END);

    ng.ng_LeftEdge = x0 + 140; ng.ng_GadgetText = (STRPTR)"Stop"; ng.ng_GadgetID = ID_STOPBTN;
    gStopBtn = g = CreateGadget(BUTTON_KIND, g, &ng, GA_Disabled, TRUE, TAG_END);
    y += 24;

    ng.ng_LeftEdge = x0; ng.ng_TopEdge = y; ng.ng_Width = GW; ng.ng_Height = 14;
    ng.ng_Flags = PLACETEXT_LEFT; ng.ng_GadgetText = (STRPTR)"Status:"; ng.ng_GadgetID = ID_STATUS; y += 18;
    gStatus = g = CreateGadget(TEXT_KIND, g, &ng, GTTX_Text, (ULONG)statusBuf, GTTX_Border, TRUE, TAG_END);

    ng.ng_TopEdge = y; ng.ng_GadgetText = (STRPTR)"Last:"; ng.ng_GadgetID = ID_ACT; y += 18;
    gAct = g = CreateGadget(TEXT_KIND, g, &ng, GTTX_Text, (ULONG)actBuf, GTTX_Border, TRUE, TAG_END);

    if (!g) return FALSE;

    win = OpenWindowTags(NULL,
        WA_Title, (ULONG)VERSION_STR,
        WA_Left, 40, WA_Top, 30,
        WA_InnerWidth, 120 + GW + 10,
        WA_InnerHeight, y + 4 - (scr->WBorTop + scr->Font->ta_YSize + 1),
        WA_PubScreen, (ULONG)scr,
        WA_Gadgets, (ULONG)glist,
        WA_IDCMP, IDCMP_CLOSEWINDOW | IDCMP_GADGETUP | IDCMP_REFRESHWINDOW,
        WA_Flags, WFLG_CLOSEGADGET | WFLG_DRAGBAR | WFLG_DEPTHGADGET | WFLG_ACTIVATE | WFLG_SMART_REFRESH,
        TAG_END);
    if (!win) return FALSE;
    GT_RefreshWindow(win, NULL);
    return TRUE;
}

/* ------------------------------------------------------------------ */
int main(void)
{
    BOOL quit = FALSE;
    ULONG sigs, winSig, serSig;
    struct IntuiMessage *msg;
    ULONG cls; UWORD code; APTR iaddr;

    IntuitionBase = (struct IntuitionBase *)OpenLibrary((STRPTR)"intuition.library", 37);
    GadToolsBase  = OpenLibrary((STRPTR)"gadtools.library", 37);
    AslBase       = OpenLibrary((STRPTR)"asl.library", 37);
    if (!IntuitionBase || !GadToolsBase || !AslBase) goto done;

    InitCrc();
    LoadPrefs();
    if (!BuildGUI()) goto done;

    while (!quit) {
        winSig = 1UL << win->UserPort->mp_SigBit;
        serSig = (serOpen && tmPort) ? (1UL << tmPort->mp_SigBit) : 0;
        sigs = Wait(winSig | serSig | SIGBREAKF_CTRL_C);

        if (sigs & SIGBREAKF_CTRL_C) quit = TRUE;
        if (serSig && (sigs & serSig)) PumpSerial();

        while ((msg = GT_GetIMsg(win->UserPort)) != NULL) {
            cls = msg->Class; code = msg->Code; iaddr = msg->IAddress;
            GT_ReplyIMsg(msg);
            switch (cls) {
            case IDCMP_CLOSEWINDOW: quit = TRUE; break;
            case IDCMP_REFRESHWINDOW:
                GT_BeginRefresh(win); GT_EndRefresh(win, TRUE); break;
            case IDCMP_GADGETUP:
                switch (((struct Gadget *)iaddr)->GadgetID) {
                case ID_BAUD:    cfg.baud = code; break;
                case ID_PARITY:  cfg.parity = code; break;
                case ID_STOP:    cfg.stop = code; break;
                case ID_FLOW:    cfg.flow = code; break;
                case ID_PICK:    PickFolder(); break;
                case ID_START:   DoStart(); break;
                case ID_STOPBTN: DoStop(); break;
                }
                break;
            }
        }
    }

done:
    if (serOpen || rdPort) CloseSerial();
    if (win)    CloseWindow(win);
    if (glist)  FreeGadgets(glist);
    if (vi)     FreeVisualInfo(vi);
    if (scr)    UnlockPubScreen(NULL, scr);
    if (AslBase) CloseLibrary(AslBase);
    if (GadToolsBase) CloseLibrary(GadToolsBase);
    if (IntuitionBase) CloseLibrary((struct Library *)IntuitionBase);
    return 0;
}
