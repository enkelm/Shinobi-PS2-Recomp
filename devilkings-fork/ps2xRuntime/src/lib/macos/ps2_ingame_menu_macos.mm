// LOCAL PATCH (macOS Metal): native WKWebView in-game F1 menu and F4 manual overlay, hosting
// launcher_assets/launcher.html inside the game NSWindow with a WebView2-compatible JS bridge shim.
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

#include "runtime/ps2_ingame_menu.h"
#include "runtime/ps2_savestate.h"
#include "runtime/ps2_settings.h"
#include "../../launcher/launcher_settings_map.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <map>
#include <mach-o/dyld.h>
#include <sstream>
#include <string>
#include <unistd.h>

void ps2xHapticPulse(float left, float right, float ms, float delayMs);
int ps2xLockstepLocalPort();

namespace ps2x::pcsx2gs
{
    void applyLiveSettings();
}

namespace fs = std::filesystem;

namespace ps2x::ingame
{
    namespace
    {
        void handleMessageFromJS(const std::string &message);
    }
}

@interface ShinobiInGameMenuHandler : NSObject <WKScriptMessageHandler>
@end

@implementation ShinobiInGameMenuHandler
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    (void)userContentController;
    if ([message.body isKindOfClass:[NSString class]])
    {
        NSString *s = (NSString *)message.body;
        ps2x::ingame::handleMessageFromJS(std::string(s.UTF8String ? s.UTF8String : ""));
    }
}
@end

namespace ps2x::ingame
{
    namespace
    {
        bool g_open = false;
        bool g_manualMode = false;
        Request g_request = Request::None;
        __weak NSWindow *g_window = nil;
        WKWebView *__strong g_webView = nil;
        ShinobiInGameMenuHandler *__strong g_handler = nil;

        fs::path pagePath()
        {
            if (const char *e = std::getenv("PS2X_MENU_PAGE"))
                return fs::path(e);
            std::error_code ec;
            if (NSString *resPath = [[NSBundle mainBundle] resourcePath])
            {
                fs::path bundled = fs::path(resPath.UTF8String) / "launcher_assets/launcher.html";
                if (fs::exists(bundled, ec))
                    return fs::absolute(bundled, ec);
            }
            if (NSString *exePath = [[NSBundle mainBundle] executablePath])
            {
                fs::path sibling = fs::path(exePath.UTF8String).parent_path() / "../Resources/launcher_assets/launcher.html";
                if (fs::exists(sibling, ec))
                    return fs::absolute(sibling, ec);
            }
            for (const char *candidate : {"launcher_assets/launcher.html", "../launcher_assets/launcher.html"})
                if (fs::exists(candidate, ec))
                    return fs::absolute(candidate, ec);
            return {};
        }

        launcher::SettingGet settingGet()
        {
            return [](const char *section, const char *key, const char *fallback) {
                const std::string value = ps2x::settings::get(section, key);
                return value.empty() ? std::string(fallback) : value;
            };
        }

        std::string jsEscape(const std::string &s)
        {
            std::string out;
            out.reserve(s.size() + 8);
            for (char c : s)
            {
                switch (c)
                {
                case '\\': out += "\\\\"; break;
                case '"': out += "\\\""; break;
                case '\n': out += "\\n"; break;
                case '\r': out += "\\r"; break;
                default: out.push_back(c); break;
                }
            }
            return out;
        }

        void postToPage(const std::string &message)
        {
            if (!g_webView)
                return;
            const std::string js = "window.__shinobiDispatch && window.__shinobiDispatch(\"" + jsEscape(message) + "\");";
            NSString *script = [NSString stringWithUTF8String:js.c_str()];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (g_webView)
                    [g_webView evaluateJavaScript:script completionHandler:nil];
            });
        }

        std::string buildInitScript()
        {
            std::ostringstream js;
            // Shim WebView2's window.chrome.webview API so launcher_assets/launcher.html runs unmodified on WKWebView.
            js << "(function(){"
               << "var listeners=[];"
               << "window.__shinobiDispatch=function(data){var ev={data:data};for(var i=0;i<listeners.length;i++){try{listeners[i](ev);}catch(e){}}};"
               << "window.chrome=window.chrome||{};"
               << "window.chrome.webview={"
               << "postMessage:function(m){window.webkit.messageHandlers.shinobiMenu.postMessage(String(m));},"
               << "addEventListener:function(t,fn){if(t==='message'&&typeof fn==='function')listeners.push(fn);}"
               << "};"
               << "})();\n";
            js << "window.__launcherInit={" << launcher::pageValues(settingGet(), false)
               << ",music:null,muted:true,ingame:true,manualOnly:" << (g_manualMode ? "true" : "false")
               << ",restart:" << (ps2x::settings::restartNeeded() ? "true" : "false")
               << ",stateSlot:" << ps2x::savestate::currentSlot() << ",stateSlots:[";
            for (int slot = 1; slot <= ps2x::savestate::kSlots; ++slot)
                js << (slot > 1 ? "," : "") << '"' << ps2x::savestate::slotLabel(slot) << '"';
            js << "]";
            const int port = ps2xLockstepLocalPort();
            js << ",online:\"" << (port == 0 ? "host" : port == 1 ? "guest" : "") << "\"";
            js << "};";
            return js.str();
        }

        bool applyAndSave(const std::map<std::string, std::string> &values)
        {
            const launcher::SettingSet set = [](const char *section, const char *key, const std::string &value) {
                ps2x::settings::set(section, key, value);
            };
            launcher::applyPageValues(values, settingGet(), set);
            ps2x::settings::save();
            ps2x::pcsx2gs::applyLiveSettings();
            return ps2x::settings::restartNeeded();
        }

        void handleMessageFromJS(const std::string &message)
        {
            std::istringstream in(message);
            std::string command, line;
            std::getline(in, command);
            if (!command.empty() && command.back() == '\r')
                command.pop_back();
            std::map<std::string, std::string> values;
            while (std::getline(in, line))
            {
                if (!line.empty() && line.back() == '\r')
                    line.pop_back();
                const size_t eq = line.find('=');
                if (eq != std::string::npos)
                    values[line.substr(0, eq)] = line.substr(eq + 1);
            }

            if (command == "resume" || command == "close")
                close();
            else if (command == "save")
                postToPage(applyAndSave(values) ? "saved:restart" : "saved:live");
            else if (command == "restart")
            {
                applyAndSave(values);
                g_request = Request::Restart;
            }
            else if (command == "quit")
                g_request = Request::Quit;
            else if (command == "savestate" || command == "loadstate")
            {
                if (values.count("slot"))
                    ps2x::savestate::setCurrentSlot(std::atoi(values["slot"].c_str()));
                g_request = command == "savestate" ? Request::SaveState : Request::LoadState;
            }
            else if (command == "stateslot")
                ps2x::savestate::setCurrentSlot(std::atoi(values["slot"].c_str()));
            else if (command == "hap")
            {
                const std::string kind = values["kind"];
                const float speed = static_cast<float>(std::clamp(std::atoi(values["v"].c_str()), 0, 100)) / 100.0f;
                if (kind == "move")
                    ps2xHapticPulse(0.95f, 0.95f, 55.0f, 0.0f);
                else if (kind == "bead")
                    ps2xHapticPulse(0.70f + 0.30f * speed, 0.70f + 0.30f * speed, 32.0f, 0.0f);
                else if (kind == "tab")
                    ps2xHapticPulse(1.0f, 1.0f, 80.0f, 0.0f);
                else if (kind == "press")
                    ps2xHapticPulse(1.0f, 1.0f, 65.0f, 0.0f);
                else if (kind == "back")
                    ps2xHapticPulse(0.80f, 0.80f, 50.0f, 0.0f);
            }
            else if (command == "manual")
            {
                std::error_code ec;
                const fs::path folder = fs::current_path(ec) / "manual";
                unsigned pages = 0;
                char name[32];
                for (;;)
                {
                    std::snprintf(name, sizeof(name), "page_%03u.png", pages + 1u);
                    if (!fs::exists(folder / name, ec))
                        break;
                    ++pages;
                }
                if (pages == 0)
                    postToPage("manual-error:Open the manual once in the launcher (Manual button) and it will be here too.");
                else
                {
                    const auto stamp = fs::last_write_time(folder / "page_001.png", ec).time_since_epoch().count();
                    NSURL *prefixUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:(folder / "page_").c_str()]];
                    postToPage("manual:" + std::to_string(pages) + "|" +
                               std::string(prefixUrl.absoluteString.UTF8String) + "|" +
                               std::to_string(static_cast<long long>(stamp % 1000000007LL)));
                }
            }
            else if (command == "openfolder")
            {
                std::error_code ec;
                NSString *dir = [NSString stringWithUTF8String:fs::current_path(ec).c_str()];
                if (dir)
                    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dir]];
            }
        }

        void layoutWebView()
        {
            if (!g_webView || !g_window || !g_window.contentView)
                return;
            const NSRect bounds = g_window.contentView.bounds;
            if (bounds.size.width < 50 || bounds.size.height < 50)
                return;
            const CGFloat scale = std::min(bounds.size.width * 0.88 / 1000.0, bounds.size.height * 0.88 / 640.0);
            const CGFloat w = 1000.0 * scale;
            const CGFloat h = 640.0 * scale;
            const NSRect frame = NSMakeRect((bounds.size.width - w) * 0.5, (bounds.size.height - h) * 0.5, w, h);
            g_webView.frame = frame;
            g_webView.pageZoom = scale;
        }

        void openImpl(void *windowHandle)
        {
            if (g_open || !windowHandle)
                return;
            NSWindow *win = (__bridge NSWindow *)windowHandle;
            if (![win isKindOfClass:[NSWindow class]] || !win.contentView)
                return;
            const fs::path page = pagePath();
            if (page.empty())
            {
                std::fprintf(stderr, "[menu] launcher_assets/launcher.html not found (PS2X_MENU_PAGE sets it)\n");
                return;
            }
            g_window = win;
            g_open = true;
            ps2x::settings::setInputBlocked(true);

            @autoreleasepool
            {
                if (!g_webView)
                {
                    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
                    g_handler = [[ShinobiInGameMenuHandler alloc] init];
                    [cfg.userContentController addScriptMessageHandler:g_handler name:@"shinobiMenu"];
                    [cfg.preferences setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
                    g_webView = [[WKWebView alloc] initWithFrame:NSZeroRect configuration:cfg];
                    [g_webView setValue:@NO forKey:@"drawsBackground"];
                    [win.contentView addSubview:g_webView positioned:NSWindowAbove relativeTo:nil];
                }
                else if (g_webView.superview != win.contentView)
                {
                    [g_webView removeFromSuperview];
                    [win.contentView addSubview:g_webView positioned:NSWindowAbove relativeTo:nil];
                }

                [g_webView.configuration.userContentController removeAllUserScripts];
                WKUserScript *init = [[WKUserScript alloc]
                      initWithSource:[NSString stringWithUTF8String:buildInitScript().c_str()]
                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                    forMainFrameOnly:YES];
                [g_webView.configuration.userContentController addUserScript:init];

                layoutWebView();
                g_webView.hidden = NO;
                NSURL *fileUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:page.c_str()]];
                NSURL *readRoot = [NSURL fileURLWithPath:[NSString stringWithUTF8String:page.parent_path().parent_path().c_str()]];
                [g_webView loadFileURL:fileUrl allowingReadAccessToURL:readRoot];
                [win makeFirstResponder:g_webView];
            }
        }
    }

    void open(void *window)
    {
        if (g_open)
            return;
        g_manualMode = false;
        openImpl(window);
    }

    void toggleManual(void *window)
    {
        if (g_open && g_manualMode)
        {
            postToPage("manualhide");
            return;
        }
        if (g_open)
            close();
        g_manualMode = true;
        openImpl(window);
    }

    void close()
    {
        if (!g_open)
            return;
        g_open = false;
        ps2x::settings::setInputBlocked(false);
        @autoreleasepool
        {
            if (g_webView)
                g_webView.hidden = YES;
            if (g_window && g_window.contentView)
                [g_window makeFirstResponder:g_window.contentView];
        }
    }

    bool isOpen() { return g_open; }

    void update(void *window)
    {
        if (!g_open)
            return;
        if (window)
            g_window = (__bridge NSWindow *)window;
        @autoreleasepool
        {
            layoutWebView();
        }
    }

    void padEvent(const char *name)
    {
        if (!g_open || !name)
            return;
        postToPage(std::string("pad:") + name);
    }

    Request takeRequest()
    {
        const Request r = g_request;
        g_request = Request::None;
        return r;
    }

    bool relaunchGame()
    {
        char exe[4096] = {};
        uint32_t size = sizeof(exe);
        if (_NSGetExecutablePath(exe, &size) != 0)
            return false;
        const pid_t pid = fork();
        if (pid == 0)
        {
            execl(exe, exe, static_cast<char *>(nullptr));
            _exit(127);
        }
        return pid > 0;
    }
}
