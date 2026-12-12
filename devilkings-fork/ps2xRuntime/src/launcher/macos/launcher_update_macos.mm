// LOCAL PATCH (macOS Metal): Native NSURLSession GitHub release check and optional studio intro fetcher
// (replaces WinHTTP in launcher_update.cpp).
#import <Foundation/Foundation.h>

#include "../launcher_update.h"

#include <algorithm>
#include <cstdlib>
#include <fstream>
#include <regex>
#include <sstream>
#include <thread>
#include <vector>

namespace fs = std::filesystem;

namespace launcher::update
{
    namespace
    {
        std::wstring widen(const std::string &s)
        {
            return std::wstring(s.begin(), s.end());
        }

        std::string readFile(const fs::path &p)
        {
            std::ifstream in(p, std::ios::binary);
            std::ostringstream ss;
            ss << in.rdbuf();
            return ss.str();
        }

        std::vector<int> versionOf(std::string text)
        {
            std::vector<int> parts;
            std::string number;
            for (char c : text + ".")
            {
                if (c >= '0' && c <= '9')
                    number += c;
                else if (!number.empty())
                {
                    parts.push_back(std::atoi(number.c_str()));
                    number.clear();
                }
            }
            return parts;
        }

        bool newer(const std::string &remote, const std::string &local)
        {
            auto a = versionOf(remote), b = versionOf(local);
            if (a.empty() || b.empty())
                return false;
            const size_t n = std::max(a.size(), b.size());
            a.resize(n, 0);
            b.resize(n, 0);
            return a > b;
        }

        bool httpGet(const std::string &urlStr, std::string *outBody, const fs::path *outFile, bool githubApi)
        {
            @autoreleasepool
            {
                NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:urlStr.c_str()]];
                if (!url)
                    return false;
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                                   cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                               timeoutInterval:10.0];
                [req setValue:@"ShinobiLauncher-macOS" forHTTPHeaderField:@"User-Agent"];
                if (githubApi)
                    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];

                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block NSData *respData = nil;
                __block NSInteger status = 0;

                NSURLSessionDataTask *task = [[NSURLSession sharedSession]
                    dataTaskWithRequest:req
                      completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                          if (!err && [resp isKindOfClass:[NSHTTPURLResponse class]])
                              status = ((NSHTTPURLResponse *)resp).statusCode;
                          respData = data;
                          dispatch_semaphore_signal(sem);
                      }];
                [task resume];
                dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC));

                if (status != 200 || !respData)
                    return false;
                if (outBody)
                    outBody->assign(static_cast<const char *>(respData.bytes), respData.length);
                if (outFile)
                {
                    std::error_code ec;
                    fs::create_directories(outFile->parent_path(), ec);
                    std::ofstream f(*outFile, std::ios::binary);
                    if (!f)
                        return false;
                    f.write(static_cast<const char *>(respData.bytes), static_cast<std::streamsize>(respData.length));
                    return f.good();
                }
                return true;
            }
        }
    }

    void cleanup(const fs::path &root)
    {
        std::error_code ec;
        fs::remove(root / "ShinobiLauncher.old", ec);
    }

    void startCheck(const fs::path &root, std::function<void(const std::wstring &)> post)
    {
        if (!post)
            return;
        std::thread([root, post = std::move(post)]() {
            const std::string localVer = readFile(root / "version.txt");
            if (localVer.empty())
                return;
            std::string body;
            if (!httpGet("https://api.github.com/repos/enkelm/Shinobi-PS2-Recomp/releases/latest", &body, nullptr, true))
                return;
            std::smatch mTag;
            if (!std::regex_search(body, mTag, std::regex("\"tag_name\"\\s*:\\s*\"([^\"]+)\"")))
                return;
            const std::string tag = mTag[1].str();
            if (!newer(tag, localVer))
                return;
            std::smatch mUrl;
            std::string url;
            if (std::regex_search(body, mUrl, std::regex("\"browser_download_url\"\\s*:\\s*\"([^\"]+macos[^\"]*\\.zip)\"")))
                url = mUrl[1].str();
            if (!url.empty())
                post(widen("update:" + tag + "|" + url));
        }).detach();
    }

    void install(const fs::path &root, const std::string &url, std::function<void(const std::wstring &)> post,
                 std::function<void()> restart)
    {
        (void)root;
        (void)url;
        (void)restart;
        if (post)
            post(L"update-error:Download the latest macOS Metal build directly from GitHub Releases.");
    }

    std::string oldCpuTier() { return {}; }

    OldCpuBuild oldCpuBuild(const fs::path &root, int *percent, std::string *error)
    {
        (void)root;
        if (percent)
            *percent = 100;
        if (error)
            error->clear();
        return OldCpuBuild::Ready;
    }

    bool studioIntro(const fs::path &root, const fs::path &video)
    {
        (void)root;
        std::error_code ec;
        return fs::exists(video, ec) && fs::file_size(video, ec) > 0u;
    }
}
