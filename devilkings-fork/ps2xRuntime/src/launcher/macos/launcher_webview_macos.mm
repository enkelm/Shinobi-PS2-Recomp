// LOCAL PATCH (macOS Metal): Native AppKit + WKWebView ShinobiLauncher hosting launcher_assets/launcher.html
// with full feature parity (ISO/CHD extraction via libchdr, PDFKit manual viewer, GCController + CoreHaptics,
// NSOpenPanel pickers, settings.ini persistence, and Metal 4 game process launch).
#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>

#include "../launcher_dualsense.h"
#include "../launcher_ini.h"
#include "../launcher_iso.h"
#include "../launcher_manual.h"
#include "../launcher_pads.h"
#include "../launcher_settings_map.h"
#include "../launcher_update.h"

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <mach-o/dyld.h>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace fs = std::filesystem;

namespace
{
    fs::path g_root;
    fs::path g_gameDir;
    fs::path g_assetsDir;
    fs::path g_page;
    launcher::Ini g_game;
    launcher::Ini g_mine;
    std::atomic<bool> g_installing{false};
    std::atomic<bool> g_gameRunning{false};
    NSWindow *g_window = nil;
    WKWebView *g_webView = nil;
    NSTask *g_gameTask = nil;

    std::string narrow(const std::wstring &w)
    {
        return std::string(w.begin(), w.end());
    }

    bool truthy(const std::string &v)
    {
        return v == "true" || v == "1" || v == "yes" || v == "on";
    }

    std::string jsonString(const std::string &s)
    {
        std::string out = "\"";
        for (unsigned char c : s)
        {
            switch (c)
            {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20)
                {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                }
                else
                    out += static_cast<char>(c);
                break;
            }
        }
        out += "\"";
        return out;
    }

    fs::path executableDir()
    {
        char buf[4096] = {};
        uint32_t sz = sizeof(buf);
        if (_NSGetExecutablePath(buf, &sz) == 0)
            return fs::weakly_canonical(fs::path(buf)).parent_path();
        return fs::current_path();
    }

    void resolvePaths()
    {
        const fs::path exeDir = executableDir();
        std::error_code ec;
        // Search bundle Resources, repo root, and parent folders for launcher_assets/launcher.html.
        const std::vector<fs::path> candidates = {
            exeDir / "../Resources",
            exeDir,
            exeDir / "../../..",
            exeDir / "../../../..",
            fs::current_path(),
        };
        g_root = exeDir;
        for (const auto &c : candidates)
        {
            if (fs::exists(c / "launcher_assets/launcher.html", ec))
            {
                g_root = fs::weakly_canonical(c, ec);
                break;
            }
        }
        g_assetsDir = g_root / "launcher_assets";
        g_page = g_assetsDir / "launcher.html";

        // Prefer an existing repo-level game/ directory (so development builds share game/ and saves/),
        // otherwise store extracted game data in ~/Library/Application Support/Shinobi-PS2-Recomp/game
        // rather than inside the read-only .app bundle.
        g_gameDir.clear();
        const std::vector<fs::path> gameCandidates = {
            fs::current_path() / "game",
            exeDir / "../../../../../game",
            exeDir / "../../../../../../game",
            exeDir / "../../../../../../../game",
        };
        for (const auto &gc : gameCandidates)
        {
            if (fs::exists(gc / "SLUS_204.59", ec) || fs::exists(gc / "SLUS_204.59;1", ec))
            {
                g_gameDir = fs::weakly_canonical(gc, ec);
                break;
            }
        }
        if (g_gameDir.empty())
        {
            if (const char *home = std::getenv("HOME"); home && *home)
                g_gameDir = fs::path(home) / "Library/Application Support/Shinobi-PS2-Recomp/game";
            else
                g_gameDir = g_root / "game";
        }
        fs::create_directories(g_gameDir, ec);
    }

    bool gameInstalled()
    {
        std::error_code ec;
        return fs::exists(g_gameDir / "SLUS_204.59", ec) || fs::exists(g_gameDir / "SLUS_204.59;1", ec);
    }

    bool isoFileExists()
    {
        std::error_code ec;
        const std::string iso = g_mine.get("game", "iso", "");
        return !iso.empty() && fs::exists(fs::path(iso), ec);
    }

    fs::path savesFolder()
    {
        std::error_code ec;
        const fs::path p = g_gameDir / "saves";
        fs::create_directories(p, ec);
        return p;
    }

    fs::path findGameBinary()
    {
        const fs::path exeDir = executableDir();
        std::error_code ec;
        const std::vector<fs::path> candidates = {
            exeDir / "ps2EntryRunner",
            exeDir / "Shinobi",
            g_root / "bin/Shinobi",
            g_root / "devilkings-fork/out/build-macos/ps2xRuntime/ps2EntryRunner",
        };
        for (const auto &c : candidates)
        {
            if (fs::exists(c, ec))
                return fs::weakly_canonical(c, ec);
        }
        return {};
    }

    fs::path findBridgeDylib()
    {
        const fs::path exeDir = executableDir();
        std::error_code ec;
        const std::vector<fs::path> candidates = {
            exeDir / "../Frameworks/librrv-pcsx2-gs-bridge.dylib",
            exeDir / "pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib",
            g_root / "build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib",
            g_root / "pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib",
        };
        for (const auto &c : candidates)
        {
            if (fs::exists(c, ec))
                return fs::weakly_canonical(c, ec);
        }
        return {};
    }

    void postToPage(const std::string &msg)
    {
        std::string copy = msg;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_webView)
                return;
            NSString *payload = [NSString stringWithUTF8String:copy.c_str()];
            if (!payload)
                return;
            NSData *json = [NSJSONSerialization dataWithJSONObject:@[payload] options:0 error:nil];
            if (!json)
                return;
            NSString *arr = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
            NSString *js = [NSString stringWithFormat:@"window.__shinobiReceive && window.__shinobiReceive((%@)[0]);", arr];
            [g_webView evaluateJavaScript:js completionHandler:nil];
        });
    }

    void postWToPage(const std::wstring &msg)
    {
        postToPage(narrow(msg));
    }

    std::string initScript()
    {
        const launcher::SettingGet get = [](const char *section, const char *key, const char *fallback) {
            return g_game.get(section, key, fallback);
        };
        std::string ver = "macos-metal";
        if (std::ifstream in(g_root / "version.txt"); in)
        {
            std::getline(in, ver);
            ver.erase(std::remove_if(ver.begin(), ver.end(), [](unsigned char c) { return std::isspace(c) != 0; }), ver.end());
        }
        std::ostringstream js;
        js << "window.__launcherInit={"
           << launcher::pageValues(get, truthy(g_mine.get("launcher", "diagnostics", "false")))
           << ",music:null"
           << ",musicName:\"\""
           << ",padKind:" << jsonString(launcher::pads::kind())
           << ",defRes:\"1440p\""
           << ",version:" << jsonString(ver)
           << ",jukebox:{}"
           << ",muted:" << (truthy(g_mine.get("launcher", "music_muted", "false")) ? "true" : "false")
           << ",iso:" << jsonString(g_mine.get("game", "iso", ""))
           << ",savesDir:" << jsonString(savesFolder().string())
           << ",isoFound:" << (isoFileExists() ? "true" : "false")
           << ",installed:" << (gameInstalled() ? "true" : "false")
           << "};";
        return js.str();
    }

    bool applyAndSave(const std::map<std::string, std::string> &v, std::string &error)
    {
        const launcher::SettingGet get = [](const char *section, const char *key, const char *fallback) {
            return g_game.get(section, key, fallback);
        };
        const launcher::SettingSet set = [](const char *section, const char *key, const std::string &value) {
            g_game.set(section, key, value);
        };
        const bool diagnostics = launcher::applyPageValues(v, get, set);
        g_mine.set("launcher", "diagnostics", diagnostics ? "true" : "false");
        // Ensure Metal backend is preserved on macOS
        if (g_game.get("video", "pcsx2_renderer", "").empty())
            g_game.set("video", "pcsx2_renderer", "metal");
        if (!g_game.save((g_gameDir / "settings.ini").string()))
        {
            error = "Could not write " + (g_gameDir / "settings.ini").string();
            return false;
        }
        g_mine.save((g_root / "launcher.ini").string());
        return true;
    }

    bool startGame(std::string &error)
    {
        if (g_gameRunning.load())
            return true;
        const fs::path bin = findGameBinary();
        if (bin.empty())
        {
            error = "Game binary (ps2EntryRunner) not built yet. Recompile SLUS_204.59 first.";
            return false;
        }
        const fs::path elf = g_gameDir / "SLUS_204.59";
        std::error_code ec;
        if (!fs::exists(elf, ec))
        {
            error = "SLUS_204.59 not found in game/. Select and install your Shinobi ISO/CHD first.";
            return false;
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:bin.string().c_str()]];
        task.arguments = @[[NSString stringWithUTF8String:elf.string().c_str()]];
        task.currentDirectoryURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:g_gameDir.string().c_str()]];

        NSMutableDictionary<NSString *, NSString *> *env =
            [[[NSProcessInfo processInfo] environment] mutableCopy];
        const fs::path dylib = findBridgeDylib();
        if (!dylib.empty())
            env[@"PS2X_PCSX2_GS_BRIDGE"] = [NSString stringWithUTF8String:dylib.string().c_str()];
        env[@"PS2X_SETTINGS_PATH"] = [NSString stringWithUTF8String:(g_gameDir / "settings.ini").string().c_str()];
        task.environment = env;

        task.terminationHandler = ^(NSTask *t) {
            (void)t;
            g_gameRunning.store(false);
            g_gameTask = nil;
            postToPage("exited");
        };

        NSError *launchErr = nil;
        if (![task launchAndReturnError:&launchErr])
        {
            error = launchErr ? launchErr.localizedDescription.UTF8String : "Failed to launch game process.";
            return false;
        }
        g_gameTask = task;
        g_gameRunning.store(true);
        return true;
    }

    void pickFileAndRun(NSString *title, NSArray<NSString *> *exts, std::function<void(const fs::path &)> onPicked)
    {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.title = title;
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        // Include generic UTTypeData alongside extension UTTypes so macOS never grays out .iso / .chd / .bin files.
        NSMutableArray<UTType *> *types = [NSMutableArray array];
        for (NSString *ext in exts)
        {
            UTType *t = [UTType typeWithFilenameExtension:ext];
            if (t)
                [types addObject:t];
        }
        if ([exts containsObject:@"iso"])
            [types addObject:UTTypeData];
        if (types.count > 0)
            panel.allowedContentTypes = types;

        [panel beginSheetModalForWindow:g_window
                      completionHandler:^(NSModalResponse resp) {
                          if (resp == NSModalResponseOK && panel.URL)
                              onPicked(fs::path(panel.URL.path.UTF8String));
                      }];
    }

    void handleWebMessage(const std::string &message)
    {
        std::istringstream in(message);
        std::string cmd, line;
        std::getline(in, cmd);
        if (!cmd.empty() && cmd.back() == '\r')
            cmd.pop_back();
        std::map<std::string, std::string> values;
        while (std::getline(in, line))
        {
            if (!line.empty() && line.back() == '\r')
                line.pop_back();
            const size_t eq = line.find('=');
            if (eq != std::string::npos)
                values[line.substr(0, eq)] = line.substr(eq + 1);
        }

        std::string error;
        if (cmd == "save")
        {
            postToPage(applyAndSave(values, error) ? "saved" : ("error:" + error));
        }
        else if (cmd == "play")
        {
            if (!applyAndSave(values, error) || !startGame(error))
                postToPage("error:" + error);
            else
                postToPage("starting");
        }
        else if (cmd == "browseiso")
        {
            pickFileAndRun(@"Select Shinobi (USA) PS2 Disc Image", @[@"iso", @"chd", @"bin", @"img"],
                           [](const fs::path &picked) {
                               const auto chk = launcher::iso::check(picked, "SLUS_204.59");
                               if (!chk.ok)
                               {
                                   postToPage("error:" + chk.message);
                                   return;
                               }
                               g_mine.set("game", "iso", picked.string());
                               g_mine.save((g_root / "launcher.ini").string());
                               postToPage("iso:" + picked.string());
                           });
        }
        else if (cmd == "installiso")
        {
            if (g_installing.exchange(true))
                return;
            const fs::path isoPath(g_mine.get("game", "iso", ""));
            std::thread([isoPath]() {
                const std::string err = launcher::iso::extractAll(
                    isoPath, g_gameDir, [](int pct, const std::string &name) -> bool {
                        postToPage("install-progress:" + std::to_string(pct) + "|" + name);
                        return true;
                    });
                g_installing.store(false);
                if (!err.empty())
                    postToPage("install-error:" + err);
                else
                    postToPage("installed");
            }).detach();
        }
        else if (cmd == "manualpick")
        {
            pickFileAndRun(@"Select Shinobi Manual PDF", @[@"pdf"], [](const fs::path &pdf) {
                std::thread([pdf]() {
                    const fs::path outDir = g_gameDir / "manual";
                    const std::string err = launcher::manual::render(pdf, outDir, 1200u, [](uint32_t done, uint32_t total) {
                        const int pct = total > 0 ? static_cast<int>((done * 100u) / total) : 100;
                        postToPage("manual-progress:" + std::to_string(pct));
                    });
                    if (!err.empty())
                        postToPage("error:" + err);
                    else
                        postToPage("manual:" + std::to_string(launcher::manual::cachedPages(outDir)));
                }).detach();
            });
        }
        else if (cmd == "manual")
        {
            const uint32_t pages = launcher::manual::cachedPages(g_gameDir / "manual");
            postToPage("manual:" + std::to_string(pages));
        }
        else if (cmd == "mute")
        {
            g_mine.set("launcher", "music_muted", values["muted"] == "1" ? "true" : "false");
            g_mine.save((g_root / "launcher.ini").string());
        }
        else if (cmd == "hap")
        {
            const std::string kind = values["kind"];
            if (kind == "press")
                launcher::dualsense::tap(0.25f, 0.35f, 35);
            else if (kind == "nav")
                launcher::dualsense::tap(0.0f, 0.15f, 20);
        }
        else if (cmd == "openfolder")
        {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:g_gameDir.string().c_str()]]];
        }
        else if (cmd == "opensaves")
        {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:savesFolder().string().c_str()]]];
        }
        else if (cmd == "openlogs")
        {
            const fs::path logs = g_gameDir / "logs";
            std::error_code ec;
            fs::create_directories(logs, ec);
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:logs.string().c_str()]]];
        }
        else if (cmd == "minimize")
        {
            if (g_window)
                [g_window miniaturize:nil];
        }
        else if (cmd == "maximize")
        {
            if (g_window)
                [g_window zoom:nil];
        }
        else if (cmd == "close" || cmd == "quit")
        {
            [NSApp terminate:nil];
        }
    }
}

@interface ShinobiLauncherBridge : NSObject <WKScriptMessageHandler, WKNavigationDelegate, NSWindowDelegate>
@end

@implementation ShinobiLauncherBridge
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    (void)userContentController;
    if ([message.body isKindOfClass:[NSString class]])
        handleWebMessage(((NSString *)message.body).UTF8String);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    (void)webView;
    (void)navigation;
    postToPage(g_window && g_window.isZoomed ? "max:1" : "max:0");
}

- (void)windowWillClose:(NSNotification *)notification
{
    (void)notification;
    [NSApp terminate:nil];
}
@end

int main(int argc, char **argv)
{
    @autoreleasepool
    {
        resolvePaths();
        launcher::update::cleanup(g_root);
        g_mine.load((g_root / "launcher.ini").string());
        g_game.load((g_gameDir / "settings.ini").string());
        if (g_game.get("video", "renderer", "").empty())
            g_game.set("video", "renderer", "pcsx2");
        if (g_game.get("video", "pcsx2_renderer", "").empty())
            g_game.set("video", "pcsx2_renderer", "metal");
        if (g_game.get("video", "render_scale", "").empty())
            g_game.set("video", "render_scale", "3");

        bool smoke = false;
        for (int i = 1; i < argc; ++i)
        {
            if (std::strcmp(argv[i], "--smoke") == 0)
                smoke = true;
        }
        if (smoke)
        {
            std::fprintf(stderr, "[launcher-macos] root=%s page=%s exists=%d padKind=%s\n",
                         g_root.string().c_str(), g_page.string().c_str(),
                         fs::exists(g_page) ? 1 : 0, launcher::pads::kind().c_str());
            return fs::exists(g_page) ? 0 : 1;
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        ShinobiLauncherBridge *bridge = [[ShinobiLauncherBridge alloc] init];

        NSRect frame = NSMakeRect(0, 0, 1100, 720);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        g_window = [[NSWindow alloc] initWithContentRect:frame
                                               styleMask:style
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
        g_window.title = @"Shinobi (PS2 Recomp) — macOS Metal 4";
        g_window.minSize = NSMakeSize(900, 600);
        g_window.delegate = bridge;
        [g_window center];

        WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
        [cfg.userContentController addScriptMessageHandler:bridge name:@"shinobi"];

        // Inject WebView2 compatibility shim + __launcherInit before launcher.html scripts execute.
        NSString *shimJs = @"window.__shinobiListeners=[];"
                            "window.__shinobiReceive=function(m){for(var i=0;i<window.__shinobiListeners.length;++i)window.__shinobiListeners[i]({data:m});};"
                            "window.chrome=window.chrome||{};"
                            "window.chrome.webview={"
                            "  postMessage:function(m){window.webkit.messageHandlers.shinobi.postMessage(String(m));},"
                            "  addEventListener:function(t,fn){if(t==='message')window.__shinobiListeners.push(fn);}"
                            "};";
        [cfg.userContentController addUserScript:[[WKUserScript alloc] initWithSource:shimJs
                                                                        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                     forMainFrameOnly:YES]];
        NSString *initJs = [NSString stringWithUTF8String:initScript().c_str()];
        [cfg.userContentController addUserScript:[[WKUserScript alloc] initWithSource:initJs
                                                                        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                                     forMainFrameOnly:YES]];

        g_webView = [[WKWebView alloc] initWithFrame:g_window.contentView.bounds configuration:cfg];
        g_webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        g_webView.navigationDelegate = bridge;
        [g_window.contentView addSubview:g_webView];

        if (fs::exists(g_page))
        {
            NSURL *pageUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:g_page.string().c_str()]];
            NSURL *readUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:g_root.string().c_str()]];
            [g_webView loadFileURL:pageUrl allowingReadAccessToURL:readUrl];
        }
        else
        {
            [g_webView loadHTMLString:@"<html><body style='background:#16161a;color:#eee;font-family:sans-serif;padding:40px'><h2>Shinobi Launcher</h2><p>launcher_assets/launcher.html not found.</p></body></html>"
                              baseURL:nil];
        }

        launcher::pads::watch(postWToPage);
        launcher::dualsense::start(postWToPage);
        launcher::update::startCheck(g_root, postWToPage);

        [g_window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp run];
        return 0;
    }
}
