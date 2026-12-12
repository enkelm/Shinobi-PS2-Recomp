// LOCAL PATCH (macOS Metal): native NSURLSession HTTP/HTTPS client for online co-op lobby requests.
#import <Foundation/Foundation.h>

#include "../net/ps2_net_http.h"

#include <sstream>

namespace ps2x::net
{
    HttpResult httpRequestMacOS(const std::string &method, const std::string &url, const std::string &body,
                                int timeoutMs, const std::string &extraHeaders)
    {
        HttpResult result;
        @autoreleasepool
        {
            NSString *urlStr = [NSString stringWithUTF8String:url.c_str()];
            NSURL *nsUrl = urlStr ? [NSURL URLWithString:urlStr] : nil;
            if (!nsUrl)
            {
                result.error = "bad lobby address";
                return result;
            }

            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:nsUrl];
            req.HTTPMethod = [NSString stringWithUTF8String:method.c_str()];
            req.timeoutInterval = (timeoutMs > 0 ? timeoutMs : 5000) / 1000.0;
            [req setValue:@"ShinobiOnline/1" forHTTPHeaderField:@"User-Agent"];
            [req setValue:@"text/plain" forHTTPHeaderField:@"Content-Type"];

            if (!extraHeaders.empty())
            {
                std::istringstream ss(extraHeaders);
                std::string line;
                while (std::getline(ss, line))
                {
                    if (!line.empty() && line.back() == '\r')
                        line.pop_back();
                    const size_t colon = line.find(':');
                    if (colon == std::string::npos || colon == 0)
                        continue;
                    std::string k = line.substr(0, colon);
                    std::string v = line.substr(colon + 1);
                    while (!v.empty() && (v.front() == ' ' || v.front() == '\t'))
                        v.erase(v.begin());
                    NSString *nk = [NSString stringWithUTF8String:k.c_str()];
                    NSString *nv = [NSString stringWithUTF8String:v.c_str()];
                    if (nk && nv)
                        [req setValue:nv forHTTPHeaderField:nk];
                }
            }

            if (!body.empty())
                req.HTTPBody = [NSData dataWithBytes:body.data() length:body.size()];

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSData *respData = nil;
            __block NSHTTPURLResponse *httpResp = nil;
            __block NSError *reqErr = nil;

            NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
            cfg.timeoutIntervalForRequest = req.timeoutInterval;
            cfg.timeoutIntervalForResource = req.timeoutInterval;
            NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

            NSURLSessionDataTask *task =
                [session dataTaskWithRequest:req
                           completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                               respData = data;
                               if ([response isKindOfClass:[NSHTTPURLResponse class]])
                                   httpResp = (NSHTTPURLResponse *)response;
                               reqErr = error;
                               dispatch_semaphore_signal(sem);
                           }];
            [task resume];

            const int64_t waitNs = static_cast<int64_t>(timeoutMs > 0 ? timeoutMs : 5000) * NSEC_PER_MSEC;
            const long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, waitNs));
            [session invalidateAndCancel];

            if (timedOut != 0 || reqErr || !httpResp)
            {
                result.error = "the lobby could not be reached";
                return result;
            }

            result.status = static_cast<int>(httpResp.statusCode);
            if (respData && respData.length > 0)
            {
                const size_t len = respData.length > 65536u ? 65536u : respData.length;
                result.body.assign(static_cast<const char *>(respData.bytes), len);
            }
        }
        return result;
    }
}
