/* The kitty keyboard protocol (https://sw.kovidgoyal.net/kitty/keyboard-protocol/):
 * the flag stacks programs push with CSI > u, and key events encoded the way
 * kitty 0.51 encodes them. Legacy keys stay with ft_key, which the encoder
 * hands back to when the flags leave a key in its legacy form. */
#include "engine_internal.h"
#include "vterm_internal.h"
#include <xkbcommon/xkbcommon.h>
#include <xkbcommon/xkbcommon-keysyms.h>
#include <stdio.h>
#include <string.h>

enum { DISAMBIGUATE=1, EVENT_TYPES=2, ALTERNATE_KEYS=4, ALL_KEYS=8, ASSOCIATED_TEXT=16, FLAG_MASK=31 };

static FT *terminal(VTermState *state) {
    VTermScreen *screen=state->vt->screen;
    return screen ? vterm_screen_get_cbdata(screen) : NULL;
}

static uint8_t *current(FT *t) {
    const int screen=t->alternate;
    return &t->key_flags[screen][t->key_depth[screen]];
}

void ft_keyboard_protocol_enable(FT *t) { t->key_protocol=true; }
int ft_keyboard_flags(const FT *t) {
    const int screen=t->alternate;
    return t->key_protocol ? t->key_flags[screen][t->key_depth[screen]] : 0;
}

/* RIS ends every program's enhancements on both screens. */
void ft_vterm_keyboard_reset(VTermState *state, int hard) {
    FT *t=terminal(state);
    if (!t || !hard) return;
    memset(t->key_flags,0,sizeof t->key_flags);
    memset(t->key_depth,0,sizeof t->key_depth);
}

/* CSI ? u queries, CSI > f u pushes, CSI < n u pops and CSI = f ; m u sets.
 * Each screen keeps its own stack; entry 0 is the base a pop never removes. */
int ft_keyboard_csi(FT *t, char leader, const long args[], int argcount) {
    if (!t->key_protocol) return 0;
    const int screen=t->alternate;
    uint8_t *stack=t->key_flags[screen];
    uint8_t *depth=&t->key_depth[screen];
    const long first=argcount>0 && CSI_ARG(args[0])!=CSI_ARG_MISSING ? CSI_ARG(args[0]) : -1;
    switch (leader) {
    case '?': {
        char reply[16];
        const int n=snprintf(reply,sizeof reply,"\033[?%du",*current(t));
        if (n>0 && (size_t)n<sizeof reply) ft_reply(t,reply,(size_t)n);
        return 1;
    }
    case '>':
        /* A full stack drops its oldest pushed entry. */
        if (*depth+1>=KEY_STACK) memmove(stack+1,stack+2,KEY_STACK-2);
        else (*depth)++;
        stack[*depth]=first>0 ? (uint8_t)(first&FLAG_MASK) : 0;
        return 1;
    case '<': {
        const long count=first>0 ? first : 1;
        if (count>=*depth) { *depth=0; stack[0]=0; }
        else *depth-=(uint8_t)count;
        return 1;
    }
    case '=': {
        const uint8_t flags=first>0 ? (uint8_t)(first&FLAG_MASK) : 0;
        const long mode=argcount>1 && CSI_ARG(args[1])!=CSI_ARG_MISSING ? CSI_ARG(args[1]) : 1;
        uint8_t *top=current(t);
        if (mode==1) *top=flags;
        else if (mode==2) *top|=flags;
        else if (mode==3) *top&=(uint8_t)~flags;
        return 1;
    }
    default:
        return 0;
    }
}

struct functional { xkb_keysym_t sym; uint32_t number; char final; };
static const struct functional functional_keys[]={
    {XKB_KEY_Escape,27,'u'}, {XKB_KEY_Return,13,'u'}, {XKB_KEY_Tab,9,'u'}, {XKB_KEY_ISO_Left_Tab,9,'u'},
    {XKB_KEY_BackSpace,127,'u'}, {XKB_KEY_Insert,2,'~'}, {XKB_KEY_Delete,3,'~'},
    {XKB_KEY_Left,1,'D'}, {XKB_KEY_Right,1,'C'}, {XKB_KEY_Up,1,'A'}, {XKB_KEY_Down,1,'B'},
    {XKB_KEY_Page_Up,5,'~'}, {XKB_KEY_Page_Down,6,'~'}, {XKB_KEY_Home,1,'H'}, {XKB_KEY_End,1,'F'},
    {XKB_KEY_Caps_Lock,57358,'u'}, {XKB_KEY_Scroll_Lock,57359,'u'}, {XKB_KEY_Num_Lock,57360,'u'},
    {XKB_KEY_Print,57361,'u'}, {XKB_KEY_Pause,57362,'u'}, {XKB_KEY_Menu,57363,'u'},
    {XKB_KEY_F1,1,'P'}, {XKB_KEY_F2,1,'Q'}, {XKB_KEY_F3,13,'~'}, {XKB_KEY_F4,1,'S'},
    {XKB_KEY_F5,15,'~'}, {XKB_KEY_F6,17,'~'}, {XKB_KEY_F7,18,'~'}, {XKB_KEY_F8,19,'~'},
    {XKB_KEY_F9,20,'~'}, {XKB_KEY_F10,21,'~'}, {XKB_KEY_F11,23,'~'}, {XKB_KEY_F12,24,'~'},
    {XKB_KEY_KP_Decimal,57409,'u'}, {XKB_KEY_KP_Divide,57410,'u'}, {XKB_KEY_KP_Multiply,57411,'u'},
    {XKB_KEY_KP_Subtract,57412,'u'}, {XKB_KEY_KP_Add,57413,'u'}, {XKB_KEY_KP_Enter,57414,'u'},
    {XKB_KEY_KP_Equal,57415,'u'}, {XKB_KEY_KP_Separator,57416,'u'}, {XKB_KEY_KP_Left,57417,'u'},
    {XKB_KEY_KP_Right,57418,'u'}, {XKB_KEY_KP_Up,57419,'u'}, {XKB_KEY_KP_Down,57420,'u'},
    {XKB_KEY_KP_Page_Up,57421,'u'}, {XKB_KEY_KP_Page_Down,57422,'u'}, {XKB_KEY_KP_Home,57423,'u'},
    {XKB_KEY_KP_End,57424,'u'}, {XKB_KEY_KP_Insert,57425,'u'}, {XKB_KEY_KP_Delete,57426,'u'},
    {XKB_KEY_KP_Begin,1,'E'},
    {XKB_KEY_XF86AudioPlay,57428,'u'}, {XKB_KEY_XF86AudioPause,57429,'u'}, {XKB_KEY_XF86AudioStop,57432,'u'},
    {XKB_KEY_XF86AudioForward,57433,'u'}, {XKB_KEY_XF86AudioRewind,57434,'u'}, {XKB_KEY_XF86AudioNext,57435,'u'},
    {XKB_KEY_XF86AudioPrev,57436,'u'}, {XKB_KEY_XF86AudioRecord,57437,'u'},
    {XKB_KEY_XF86AudioLowerVolume,57438,'u'}, {XKB_KEY_XF86AudioRaiseVolume,57439,'u'},
    {XKB_KEY_XF86AudioMute,57440,'u'},
    {XKB_KEY_Shift_L,57441,'u'}, {XKB_KEY_Control_L,57442,'u'}, {XKB_KEY_Alt_L,57443,'u'},
    {XKB_KEY_Super_L,57444,'u'}, {XKB_KEY_Hyper_L,57445,'u'}, {XKB_KEY_Meta_L,57446,'u'},
    {XKB_KEY_Shift_R,57447,'u'}, {XKB_KEY_Control_R,57448,'u'}, {XKB_KEY_Alt_R,57449,'u'},
    {XKB_KEY_Super_R,57450,'u'}, {XKB_KEY_Hyper_R,57451,'u'}, {XKB_KEY_Meta_R,57452,'u'},
    {XKB_KEY_ISO_Level3_Shift,57453,'u'}, {XKB_KEY_ISO_Level5_Shift,57454,'u'},
};

static const struct functional *functional(xkb_keysym_t sym, struct functional *scratch) {
    if (sym>=XKB_KEY_F13 && sym<=XKB_KEY_F35) { *scratch=(struct functional){sym,57376+(sym-XKB_KEY_F13),'u'}; return scratch; }
    if (sym>=XKB_KEY_KP_0 && sym<=XKB_KEY_KP_9) { *scratch=(struct functional){sym,57399+(sym-XKB_KEY_KP_0),'u'}; return scratch; }
    for (size_t i=0;i<sizeof functional_keys/sizeof functional_keys[0];i++)
        if (functional_keys[i].sym==sym) return &functional_keys[i];
    return NULL;
}

/* The modifier a modifier key changes: Wayland reports the state from before
 * the key, kitty the state after it. */
static int modifier_bit(xkb_keysym_t sym) {
    switch (sym) {
    case XKB_KEY_Shift_L: case XKB_KEY_Shift_R: return FT_KEY_SHIFT;
    case XKB_KEY_Control_L: case XKB_KEY_Control_R: return FT_KEY_CTRL;
    case XKB_KEY_Alt_L: case XKB_KEY_Alt_R: return FT_KEY_ALT;
    case XKB_KEY_Super_L: case XKB_KEY_Super_R: return FT_KEY_SUPER;
    case XKB_KEY_Hyper_L: case XKB_KEY_Hyper_R: return FT_KEY_HYPER;
    case XKB_KEY_Meta_L: case XKB_KEY_Meta_R: return FT_KEY_META;
    case XKB_KEY_Caps_Lock: return FT_KEY_CAPS_LOCK;
    case XKB_KEY_Num_Lock: return FT_KEY_NUM_LOCK;
    default: return 0;
    }
}

/* Without disambiguation kitty reports the keypad as the keys it stands for;
 * the digits keep their own numbers. */
static xkb_keysym_t main_key(xkb_keysym_t sym) {
    switch (sym) {
    case XKB_KEY_KP_Enter: return XKB_KEY_Return;
    case XKB_KEY_KP_Left: return XKB_KEY_Left;
    case XKB_KEY_KP_Right: return XKB_KEY_Right;
    case XKB_KEY_KP_Up: return XKB_KEY_Up;
    case XKB_KEY_KP_Down: return XKB_KEY_Down;
    case XKB_KEY_KP_Page_Up: return XKB_KEY_Page_Up;
    case XKB_KEY_KP_Page_Down: return XKB_KEY_Page_Down;
    case XKB_KEY_KP_Home: return XKB_KEY_Home;
    case XKB_KEY_KP_End: return XKB_KEY_End;
    case XKB_KEY_KP_Insert: return XKB_KEY_Insert;
    case XKB_KEY_KP_Delete: return XKB_KEY_Delete;
    case XKB_KEY_KP_Decimal: return XKB_KEY_period;
    case XKB_KEY_KP_Divide: return XKB_KEY_slash;
    case XKB_KEY_KP_Multiply: return XKB_KEY_asterisk;
    case XKB_KEY_KP_Subtract: return XKB_KEY_minus;
    case XKB_KEY_KP_Add: return XKB_KEY_plus;
    case XKB_KEY_KP_Equal: return XKB_KEY_equal;
    case XKB_KEY_KP_Separator: return XKB_KEY_comma;
    default: return sym;
    }
}

static uint32_t codepoint(xkb_keysym_t sym) {
    return sym ? xkb_keysym_to_utf32(xkb_keysym_to_lower(sym)) : 0;
}

/* Text a key types: not a control character, which kitty never reports. */
static bool printable(const FT_KeyEvent *ev) {
    if (!ev->text || !ev->len) return false;
    const unsigned char first=(unsigned char)ev->text[0];
    return first>=0x20 && first!=0x7f;
}

static int append(char *buf, int n, int size, const char *format, uint32_t value) {
    if (n<0 || n>=size) return size;
    const int written=snprintf(buf+n,(size_t)(size-n),format,value);
    return written<0 ? size : n+written;
}

/* Codepoints of valid UTF-8 text, colon-separated; malformed bytes end it. */
static int append_text(char *buf, int n, int size, const char *text, size_t len) {
    bool first=true;
    for (size_t i=0;i<len;) {
        const unsigned char ch=(unsigned char)text[i];
        uint32_t cp; int more;
        if (ch<0x80) { cp=ch; more=0; }
        else if (ch>=0xc2 && ch<=0xdf) { cp=ch&31; more=1; }
        else if (ch>=0xe0 && ch<=0xef) { cp=ch&15; more=2; }
        else if (ch>=0xf0 && ch<=0xf4) { cp=ch&7; more=3; }
        else break;
        if (i+1+(size_t)more>len) break;
        bool valid=true;
        for (int j=1;j<=more;j++) {
            const unsigned char next=(unsigned char)text[i+(size_t)j];
            if ((next&0xc0)!=0x80) { valid=false; break; }
            cp=(cp<<6)|(next&63);
        }
        if (!valid || cp>0x10ffff || (cp>=0xd800 && cp<=0xdfff)) break;
        n=append(buf,n,size,first ? "%u" : ":%u",cp);
        first=false;
        i+=1+(size_t)more;
    }
    return n;
}

bool ft_key_event(FT *t, const FT_KeyEvent *ev) {
    const int flags=ft_keyboard_flags(t);
    if (!t->vt || !flags) return false;
    const bool all=flags&ALL_KEYS, disambiguate=flags&(DISAMBIGUATE|ALL_KEYS);
    int kind=ev->kind;
    if (kind==FT_KEY_RELEASE && !(flags&EVENT_TYPES)) return true;
    if (kind==FT_KEY_REPEAT && !(flags&EVENT_TYPES)) kind=FT_KEY_PRESS;

    const xkb_keysym_t sym=disambiguate ? ev->sym : main_key(ev->sym);
    struct functional scratch;
    const struct functional *key=functional(sym,&scratch);
    int mods=ev->mods;
    const int changed=modifier_bit(sym);
    if (changed || (key && key->number>=57441)) {
        /* Modifier keys are reported only to programs that ask for every key. */
        if (!all) return true;
        if (changed==FT_KEY_CAPS_LOCK || changed==FT_KEY_NUM_LOCK) { if (kind==FT_KEY_PRESS) mods^=changed; }
        else if (kind==FT_KEY_RELEASE) mods&=~changed;
        else mods|=changed;
    }
    const int locks=FT_KEY_CAPS_LOCK|FT_KEY_NUM_LOCK;
    const int text_mods=mods&~(FT_KEY_SHIFT|locks);
    if (!all) {
        /* Enter, Tab and Backspace stay usable for typing `reset` in a shell
         * a crashed program left in this mode, and never report a release. */
        const bool editing=key && key->final=='u' && (key->number==13 || key->number==9 || key->number==127);
        if (editing && !(mods&~locks)) return kind!=FT_KEY_RELEASE ? false : true;
        if (kind!=FT_KEY_RELEASE) {
            /* Text without Ctrl, Alt or Super stays text. */
            if (printable(ev) && !text_mods) return false;
            /* Event types alone keep the legacy form of a bare Escape and of
             * text keys pressed with Shift, Alt or Ctrl; repeats with those
             * need the CSI form to say they repeat. */
            if (!disambiguate && (key ? key->number==27 && key->final=='u' && !mods
                                      : kind==FT_KEY_PRESS && !(mods&~(FT_KEY_SHIFT|FT_KEY_ALT|FT_KEY_CTRL|locks))))
                return false;
        }
    }
    if (kind!=FT_KEY_RELEASE && t->offset) ft_scroll(t,-t->offset);

    uint32_t number;
    char final;
    uint32_t shifted=0, layout=0;
    if (key) {
        number=key->number;
        final=key->final;
    } else {
        number=codepoint(sym!=ev->sym ? sym : ev->base);
        const uint32_t own=codepoint(sym);
        if (!number) number=own;
        /* Without alternate keys a program cannot map Ctrl+С back to Ctrl+C,
         * so Ctrl takes the Latin key the legacy encoding would send. */
        if (!(flags&ALTERNATE_KEYS) && (mods&FT_KEY_CTRL) && number>=128 && own && own<128) number=own;
        if (!number) return kind!=FT_KEY_RELEASE ? false : true;
        final='u';
        if (flags&ALTERNATE_KEYS) {
            if (mods&FT_KEY_SHIFT) shifted=xkb_keysym_to_utf32(ev->shifted);
            if (shifted==number) shifted=0;
            layout=codepoint(ev->base_layout);
            if (layout==number) layout=0;
        }
    }
    const bool text=all && (flags&ASSOCIATED_TEXT) && kind!=FT_KEY_RELEASE && printable(ev);
    const bool modifiers=mods || kind!=FT_KEY_PRESS;

    char buf[128];
    const int size=(int)sizeof buf;
    int n=snprintf(buf,sizeof buf,"\033[");
    if (final!='u' && final!='~' && number==1 && !modifiers) {
        n=append(buf,n,size,"%c",(uint32_t)final);
    } else {
        n=append(buf,n,size,"%u",number);
        if (shifted) n=append(buf,n,size,":%u",shifted);
        if (layout) n=append(buf,n,size,shifted ? ":%u" : "::%u",layout);
        if (modifiers || text) n=append(buf,n,size,";",0);
        if (modifiers) n=append(buf,n,size,"%u",(uint32_t)mods+1);
        if (modifiers && kind!=FT_KEY_PRESS) n=append(buf,n,size,":%u",(uint32_t)kind);
        if (text) n=append_text(buf,append(buf,n,size,";",0),size,ev->text,ev->len);
        n=append(buf,n,size,"%c",(uint32_t)final);
    }
    if (n>0 && n<size) ft_reply(t,buf,(size_t)n);
    return true;
}
