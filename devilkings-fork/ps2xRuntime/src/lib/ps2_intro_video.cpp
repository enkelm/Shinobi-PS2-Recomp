// LOCAL PATCH: studio intro video decoding (see runtime/ps2_intro_video.h). Windows Media Foundation source readers: one
// for the pictures (converted to 32-bit RGB by Media Foundation's video processor) on a worker thread that keeps a few
// pictures ready, one that decodes the sound track up front. Kept in its own file: windows.h clashes with raylib.
#include "runtime/ps2_intro_video.h"

#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <filesystem>
#include <mutex>
#include <thread>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#elif defined(PS2X_HAS_FFMPEG) && PS2X_HAS_FFMPEG
extern "C"
{
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libavutil/imgutils.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}
#if defined(__APPLE__)
#include <pthread.h>
#endif
#endif

namespace ps2x::intro
{
    std::string configuredFile()
    {
        const char *e = std::getenv("PS2X_STUDIO_INTRO");
        if (e && std::string(e) == "0")
            return std::string();
        std::string path = (e && e[0] && std::string(e) != "1") ? std::string(e) : std::string("intro/studio_intro.mp4");
        std::error_code ec;
        if (!std::filesystem::exists(path, ec))
        {
            if (e && e[0] && std::string(e) != "1")
                std::fprintf(stderr, "[intro] %s not found, no studio intro\n", path.c_str());
            return std::string();
        }
        return path;
    }

#if defined(_WIN32)
    namespace
    {
        template <class T>
        void release(T *&p)
        {
            if (p)
            {
                p->Release();
                p = nullptr;
            }
        }

        std::wstring widen(const std::string &text)
        {
            const int n = MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, nullptr, 0);
            std::wstring out(static_cast<size_t>(std::max(n, 1)), L'\0');
            MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, out.data(), n);
            out.resize(std::wcslen(out.c_str()));
            return out;
        }

        IMFSourceReader *openReader(const std::wstring &path, bool videoProcessing)
        {
            IMFAttributes *attributes = nullptr;
            if (FAILED(MFCreateAttributes(&attributes, 1)))
                return nullptr;
            if (videoProcessing)
                attributes->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
            IMFSourceReader *reader = nullptr;
            const HRESULT hr = MFCreateSourceReaderFromURL(path.c_str(), attributes, &reader);
            release(attributes);
            return SUCCEEDED(hr) ? reader : nullptr;
        }
    }

    struct Video::Impl
    {
        struct Picture
        {
            double time = 0.0;
            std::vector<uint8_t> rgba;
        };

        IMFSourceReader *reader = nullptr;
        uint32_t width = 0, height = 0;
        int32_t stride = 0;
        std::thread worker;
        std::mutex mutex;
        std::condition_variable cv;
        std::deque<Picture> ready;
        std::vector<std::vector<uint8_t>> spare;
        bool stop = false;
        bool ended = false;

        void run()
        {
            CoInitializeEx(nullptr, COINIT_MULTITHREADED);
            for (;;)
            {
                {
                    std::unique_lock<std::mutex> lock(mutex);
                    cv.wait(lock, [&] { return stop || ready.size() < 4u; });
                    if (stop)
                        break;
                }
                DWORD stream = 0, flags = 0;
                LONGLONG timestamp = 0;
                IMFSample *sample = nullptr;
                const HRESULT hr = reader->ReadSample(MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &stream, &flags, &timestamp, &sample);
                if (FAILED(hr) || (flags & MF_SOURCE_READERF_ENDOFSTREAM))
                {
                    release(sample);
                    std::lock_guard<std::mutex> lock(mutex);
                    ended = true;
                    break;
                }
                if (!sample)
                    continue;
                Picture picture;
                picture.time = static_cast<double>(timestamp) / 1e7;
                {
                    std::lock_guard<std::mutex> lock(mutex);
                    if (!spare.empty())
                    {
                        picture.rgba.swap(spare.back());
                        spare.pop_back();
                    }
                }
                picture.rgba.resize(static_cast<size_t>(width) * height * 4u);
                IMFMediaBuffer *buffer = nullptr;
                if (SUCCEEDED(sample->ConvertToContiguousBuffer(&buffer)))
                {
                    BYTE *scan0 = nullptr;
                    LONG pitch = 0;
                    IMF2DBuffer *buffer2d = nullptr;
                    BYTE *data = nullptr;
                    DWORD maxLength = 0, length = 0;
                    bool locked2d = false;
                    if (SUCCEEDED(buffer->QueryInterface(IID_PPV_ARGS(&buffer2d))) && SUCCEEDED(buffer2d->Lock2D(&scan0, &pitch)))
                        locked2d = true;
                    else if (SUCCEEDED(buffer->Lock(&data, &maxLength, &length)))
                    {
                        // Media Foundation's RGB32 rows: top-down for a positive default stride, bottom-up for a negative one.
                        pitch = stride != 0 ? stride : static_cast<LONG>(width * 4u);
                        scan0 = pitch < 0 ? data + static_cast<size_t>(-pitch) * (height - 1u) : data;
                    }
                    if (scan0)
                    {
                        for (uint32_t y = 0; y < height; ++y)
                        {
                            const uint8_t *src = scan0 + static_cast<ptrdiff_t>(pitch) * static_cast<ptrdiff_t>(y);
                            uint8_t *dst = picture.rgba.data() + static_cast<size_t>(y) * width * 4u;
                            for (uint32_t x = 0; x < width; ++x, src += 4, dst += 4)
                            {
                                dst[0] = src[2]; // BGRX -> RGBA
                                dst[1] = src[1];
                                dst[2] = src[0];
                                dst[3] = 255;
                            }
                        }
                        if (locked2d)
                            buffer2d->Unlock2D();
                        else
                            buffer->Unlock();
                    }
                    release(buffer2d);
                    release(buffer);
                }
                release(sample);
                std::lock_guard<std::mutex> lock(mutex);
                ready.push_back(std::move(picture));
            }
            CoUninitialize();
        }
    };

    Video::~Video()
    {
        if (m_impl)
        {
            {
                std::lock_guard<std::mutex> lock(m_impl->mutex);
                m_impl->stop = true;
            }
            m_impl->cv.notify_all();
            if (m_impl->worker.joinable())
                m_impl->worker.join();
            release(m_impl->reader);
        }
        MFShutdown();
    }

    std::unique_ptr<Video> Video::open(const std::string &path, bool withAudio)
    {
        const HRESULT com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
        (void)com; // RPC_E_CHANGED_MODE is fine: COM is already set up on this thread
        if (FAILED(MFStartup(MF_VERSION, MFSTARTUP_LITE)))
        {
            std::fprintf(stderr, "[intro] Media Foundation is not available, no studio intro\n");
            return nullptr;
        }
        std::unique_ptr<Video> video(new Video());
        video->m_impl = std::make_unique<Impl>();
        Impl &impl = *video->m_impl;
        const std::wstring wpath = widen(std::filesystem::absolute(path).string());

        // Pictures: 32-bit RGB through Media Foundation's video processor.
        impl.reader = openReader(wpath, true);
        if (!impl.reader)
        {
            std::fprintf(stderr, "[intro] cannot open %s\n", path.c_str());
            return nullptr;
        }
        impl.reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
        impl.reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM), TRUE);
        IMFMediaType *type = nullptr;
        MFCreateMediaType(&type);
        type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
        HRESULT hr = impl.reader->SetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM), nullptr, type);
        release(type);
        IMFMediaType *current = nullptr;
        if (FAILED(hr) || FAILED(impl.reader->GetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM), &current)))
        {
            std::fprintf(stderr, "[intro] %s: no decodable picture stream\n", path.c_str());
            return nullptr;
        }
        UINT32 w = 0, h = 0;
        MFGetAttributeSize(current, MF_MT_FRAME_SIZE, &w, &h);
        UINT32 stride = 0;
        if (SUCCEEDED(current->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride)))
            impl.stride = static_cast<int32_t>(stride);
        release(current);
        if (w == 0 || h == 0)
            return nullptr;
        impl.width = video->m_width = w;
        impl.height = video->m_height = h;
        PROPVARIANT duration;
        PropVariantInit(&duration);
        if (SUCCEEDED(impl.reader->GetPresentationAttribute(static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION, &duration)))
            video->m_seconds = static_cast<double>(duration.uhVal.QuadPart) / 1e7;
        PropVariantClear(&duration);

        // Sound: the whole track as 16-bit stereo PCM at 48 kHz (a few MB for a short intro).
        if (IMFSourceReader *audio = withAudio ? openReader(wpath, false) : nullptr)
        {
            audio->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
            if (SUCCEEDED(audio->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), TRUE)))
            {
                IMFMediaType *pcm = nullptr;
                MFCreateMediaType(&pcm);
                pcm->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
                pcm->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
                pcm->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
                pcm->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, 48000);
                pcm->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2);
                pcm->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, 4);
                pcm->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 48000 * 4);
                if (SUCCEEDED(audio->SetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr, pcm)))
                {
                    for (;;)
                    {
                        DWORD stream = 0, flags = 0;
                        LONGLONG timestamp = 0;
                        IMFSample *sample = nullptr;
                        if (FAILED(audio->ReadSample(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, &stream, &flags,
                                                     &timestamp, &sample)) ||
                            (flags & MF_SOURCE_READERF_ENDOFSTREAM))
                        {
                            release(sample);
                            break;
                        }
                        if (!sample)
                            continue;
                        IMFMediaBuffer *buffer = nullptr;
                        if (SUCCEEDED(sample->ConvertToContiguousBuffer(&buffer)))
                        {
                            BYTE *data = nullptr;
                            DWORD maxLength = 0, length = 0;
                            if (SUCCEEDED(buffer->Lock(&data, &maxLength, &length)))
                            {
                                const int16_t *samples = reinterpret_cast<const int16_t *>(data);
                                video->m_audio.insert(video->m_audio.end(), samples, samples + length / 2u);
                                buffer->Unlock();
                            }
                            release(buffer);
                        }
                        release(sample);
                    }
                }
                release(pcm);
            }
            release(audio);
        }
        std::fprintf(stderr, "[intro] %s: %ux%u, %.1f s, sound %.1f s\n", path.c_str(), w, h, video->m_seconds,
                     static_cast<double>(video->m_audio.size()) / 2.0 / 48000.0);
        impl.worker = std::thread([&impl]() { impl.run(); });
        return video;
    }

    bool Video::pictureAt(double time, std::vector<uint8_t> &rgba, bool &finished)
    {
        Impl &impl = *m_impl;
        bool got = false;
        {
            std::lock_guard<std::mutex> lock(impl.mutex);
            while (!impl.ready.empty() && impl.ready.front().time <= time)
            {
                // The caller's previous buffer (or a skipped picture's) goes back to the worker to be refilled.
                rgba.swap(impl.ready.front().rgba);
                if (impl.ready.front().rgba.capacity() != 0u && impl.spare.size() < 4u)
                    impl.spare.push_back(std::move(impl.ready.front().rgba));
                impl.ready.pop_front();
                got = true;
            }
            finished = impl.ended && impl.ready.empty();
        }
        if (got)
            impl.cv.notify_all();
        return got;
    }
#elif defined(PS2X_HAS_FFMPEG) && PS2X_HAS_FFMPEG
    struct Video::Impl
    {
        struct Picture
        {
            double time = 0.0;
            std::vector<uint8_t> rgba;
        };

        AVFormatContext *fmt = nullptr;
        AVCodecContext *vctx = nullptr;
        AVBufferRef *hwDevCtx = nullptr;
        AVPixelFormat hwPixFmt = AV_PIX_FMT_NONE;
        SwsContext *sws = nullptr;
        AVPixelFormat swsSrcFmt = AV_PIX_FMT_NONE;
        int videoStream = -1;
        uint32_t width = 0, height = 0;
        double timeBase = 0.0;
        std::thread worker;
        std::mutex mutex;
        std::condition_variable cv;
        std::deque<Picture> ready;
        std::vector<std::vector<uint8_t>> spare;
        bool stop = false;
        bool ended = false;

        void run()
        {
#if defined(__APPLE__)
            pthread_setname_np("HDVideoDecode");
#endif
            AVPacket *pkt = av_packet_alloc();
            AVFrame *frame = av_frame_alloc();
            AVFrame *swFrame = av_frame_alloc();
            for (;;)
            {
                {
                    std::unique_lock<std::mutex> lock(mutex);
                    cv.wait(lock, [&] { return stop || ready.size() < 4u; });
                    if (stop)
                        break;
                }
                int ret = av_read_frame(fmt, pkt);
                if (ret < 0)
                {
                    avcodec_send_packet(vctx, nullptr);
                    while (avcodec_receive_frame(vctx, frame) == 0)
                        pushFrame(frame, swFrame);
                    std::lock_guard<std::mutex> lock(mutex);
                    ended = true;
                    break;
                }
                if (pkt->stream_index == videoStream)
                {
                    if (avcodec_send_packet(vctx, pkt) == 0)
                    {
                        while (avcodec_receive_frame(vctx, frame) == 0)
                            pushFrame(frame, swFrame);
                    }
                }
                av_packet_unref(pkt);
            }
            av_frame_free(&swFrame);
            av_frame_free(&frame);
            av_packet_free(&pkt);
        }

        void pushFrame(AVFrame *frame, AVFrame *swFrame)
        {
            AVFrame *src = frame;
            if (hwPixFmt != AV_PIX_FMT_NONE && frame->format == hwPixFmt)
            {
                av_frame_unref(swFrame);
                if (av_hwframe_transfer_data(swFrame, frame, 0) < 0)
                    return;
                swFrame->best_effort_timestamp = frame->best_effort_timestamp;
                src = swFrame;
            }
            const AVPixelFormat srcFmt = static_cast<AVPixelFormat>(src->format);
            if (!sws || swsSrcFmt != srcFmt)
            {
                sws = sws_getCachedContext(sws, src->width, src->height, srcFmt,
                                           static_cast<int>(width), static_cast<int>(height),
                                           AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
                swsSrcFmt = srcFmt;
            }
            if (!sws)
                return;
            Picture pic;
            const int64_t pts = src->best_effort_timestamp != AV_NOPTS_VALUE ? src->best_effort_timestamp : 0;
            pic.time = static_cast<double>(pts) * timeBase;
            {
                std::lock_guard<std::mutex> lock(mutex);
                if (!spare.empty())
                {
                    pic.rgba.swap(spare.back());
                    spare.pop_back();
                }
            }
            pic.rgba.resize(static_cast<size_t>(width) * height * 4u);
            uint8_t *dstData[4] = {pic.rgba.data(), nullptr, nullptr, nullptr};
            int dstLinesize[4] = {static_cast<int>(width * 4u), 0, 0, 0};
            sws_scale(sws, src->data, src->linesize, 0, src->height, dstData, dstLinesize);
            std::lock_guard<std::mutex> lock(mutex);
            ready.push_back(std::move(pic));
        }
    };

    Video::~Video()
    {
        if (m_impl)
        {
            {
                std::lock_guard<std::mutex> lock(m_impl->mutex);
                m_impl->stop = true;
            }
            m_impl->cv.notify_all();
            if (m_impl->worker.joinable())
                m_impl->worker.join();
            if (m_impl->sws)
                sws_freeContext(m_impl->sws);
            if (m_impl->vctx)
                avcodec_free_context(&m_impl->vctx);
            if (m_impl->hwDevCtx)
                av_buffer_unref(&m_impl->hwDevCtx);
            if (m_impl->fmt)
                avformat_close_input(&m_impl->fmt);
        }
    }

    std::unique_ptr<Video> Video::open(const std::string &path, bool withAudio)
    {
        AVFormatContext *fmt = nullptr;
        if (avformat_open_input(&fmt, path.c_str(), nullptr, nullptr) < 0)
        {
            std::fprintf(stderr, "[intro] cannot open %s\n", path.c_str());
            return nullptr;
        }
        if (avformat_find_stream_info(fmt, nullptr) < 0)
        {
            avformat_close_input(&fmt);
            return nullptr;
        }
        const int vIdx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
        if (vIdx < 0)
        {
            avformat_close_input(&fmt);
            return nullptr;
        }
        const AVCodec *vCodec = avcodec_find_decoder(fmt->streams[vIdx]->codecpar->codec_id);
        if (!vCodec)
        {
            avformat_close_input(&fmt);
            return nullptr;
        }
        AVCodecContext *vctx = avcodec_alloc_context3(vCodec);
        if (!vctx || avcodec_parameters_to_context(vctx, fmt->streams[vIdx]->codecpar) < 0)
        {
            if (vctx)
                avcodec_free_context(&vctx);
            avformat_close_input(&fmt);
            return nullptr;
        }
        vctx->thread_count = 0; // auto multi-threaded decode if software fallback is used
        vctx->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;

        AVBufferRef *hwDevCtx = nullptr;
        AVPixelFormat hwPixFmt = AV_PIX_FMT_NONE;
#if defined(__APPLE__)
        // Prefer Apple Silicon VideoToolbox hardware decoding for 1080p/4K HD movies (~0% CPU).
        for (int i = 0;; ++i)
        {
            const AVCodecHWConfig *cfg = avcodec_get_hw_config(vCodec, i);
            if (!cfg)
                break;
            if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
                cfg->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX)
            {
                if (av_hwdevice_ctx_create(&hwDevCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nullptr, nullptr, 0) == 0)
                {
                    hwPixFmt = cfg->pix_fmt;
                    vctx->hw_device_ctx = av_buffer_ref(hwDevCtx);
                }
                break;
            }
        }
#endif
        if (avcodec_open2(vctx, vCodec, nullptr) < 0)
        {
            if (hwDevCtx)
                av_buffer_unref(&hwDevCtx);
            avcodec_free_context(&vctx);
            avformat_close_input(&fmt);
            return nullptr;
        }
        if (vctx->width <= 0 || vctx->height <= 0)
        {
            if (hwDevCtx)
                av_buffer_unref(&hwDevCtx);
            avcodec_free_context(&vctx);
            avformat_close_input(&fmt);
            return nullptr;
        }

        std::unique_ptr<Video> video(new Video());
        video->m_impl = std::make_unique<Impl>();
        Impl &impl = *video->m_impl;
        impl.fmt = fmt;
        impl.vctx = vctx;
        impl.hwDevCtx = hwDevCtx;
        impl.hwPixFmt = hwPixFmt;
        impl.videoStream = vIdx;
        impl.width = video->m_width = static_cast<uint32_t>(vctx->width);
        impl.height = video->m_height = static_cast<uint32_t>(vctx->height);
        impl.timeBase = av_q2d(fmt->streams[vIdx]->time_base);
        if (hwPixFmt == AV_PIX_FMT_NONE)
        {
            impl.sws = sws_getContext(vctx->width, vctx->height, vctx->pix_fmt, vctx->width, vctx->height,
                                      AV_PIX_FMT_RGBA, SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
            impl.swsSrcFmt = vctx->pix_fmt;
        }
        if (fmt->duration != AV_NOPTS_VALUE)
            video->m_seconds = static_cast<double>(fmt->duration) / static_cast<double>(AV_TIME_BASE);

        if (withAudio)
        {
            AVFormatContext *afmt = nullptr;
            if (avformat_open_input(&afmt, path.c_str(), nullptr, nullptr) == 0 &&
                avformat_find_stream_info(afmt, nullptr) >= 0)
            {
                const int aIdx = av_find_best_stream(afmt, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0);
                if (aIdx >= 0)
                {
                    const AVCodec *aCodec = avcodec_find_decoder(afmt->streams[aIdx]->codecpar->codec_id);
                    AVCodecContext *actx = aCodec ? avcodec_alloc_context3(aCodec) : nullptr;
                    if (actx && avcodec_parameters_to_context(actx, afmt->streams[aIdx]->codecpar) >= 0 &&
                        avcodec_open2(actx, aCodec, nullptr) >= 0)
                    {
                        SwrContext *swr = nullptr;
                        AVChannelLayout outLayout = AV_CHANNEL_LAYOUT_STEREO;
                        if (swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_S16, 48000, &actx->ch_layout,
                                                actx->sample_fmt, actx->sample_rate, 0, nullptr) == 0 &&
                            swr_init(swr) == 0)
                        {
                            AVPacket *pkt = av_packet_alloc();
                            AVFrame *frame = av_frame_alloc();
                            while (av_read_frame(afmt, pkt) >= 0)
                            {
                                if (pkt->stream_index == aIdx && avcodec_send_packet(actx, pkt) == 0)
                                {
                                    while (avcodec_receive_frame(actx, frame) == 0)
                                    {
                                        const int maxOut = swr_get_out_samples(swr, frame->nb_samples);
                                        std::vector<int16_t> pcm(static_cast<size_t>(std::max(maxOut, 1)) * 2u);
                                        uint8_t *outPtr[1] = {reinterpret_cast<uint8_t *>(pcm.data())};
                                        const int got = swr_convert(swr, outPtr, maxOut,
                                                                    const_cast<const uint8_t **>(frame->extended_data),
                                                                    frame->nb_samples);
                                        if (got > 0)
                                            video->m_audio.insert(video->m_audio.end(), pcm.begin(),
                                                                  pcm.begin() + static_cast<size_t>(got) * 2u);
                                    }
                                }
                                av_packet_unref(pkt);
                            }
                            av_frame_free(&frame);
                            av_packet_free(&pkt);
                            swr_free(&swr);
                        }
                    }
                    if (actx)
                        avcodec_free_context(&actx);
                }
            }
            if (afmt)
                avformat_close_input(&afmt);
        }

        std::fprintf(stderr, "[intro] %s (FFmpeg%s): %ux%u, %.1f s, sound %.1f s\n", path.c_str(),
                     impl.hwPixFmt != AV_PIX_FMT_NONE ? "+VideoToolbox" : "", impl.width, impl.height,
                     video->m_seconds, static_cast<double>(video->m_audio.size()) / 2.0 / 48000.0);
        impl.worker = std::thread([&impl]() { impl.run(); });
        return video;
    }

    bool Video::pictureAt(double time, std::vector<uint8_t> &rgba, bool &finished)
    {
        Impl &impl = *m_impl;
        bool got = false;
        {
            std::lock_guard<std::mutex> lock(impl.mutex);
            while (!impl.ready.empty() && impl.ready.front().time <= time)
            {
                rgba.swap(impl.ready.front().rgba);
                if (impl.ready.front().rgba.capacity() != 0u && impl.spare.size() < 4u)
                    impl.spare.push_back(std::move(impl.ready.front().rgba));
                impl.ready.pop_front();
                got = true;
            }
            finished = impl.ended && impl.ready.empty();
        }
        if (got)
            impl.cv.notify_all();
        return got;
    }
#else
    struct Video::Impl
    {
    };
    Video::~Video() = default;
    std::unique_ptr<Video> Video::open(const std::string &, bool) { return nullptr; }
    bool Video::pictureAt(double, std::vector<uint8_t> &, bool &finished)
    {
        finished = true;
        return false;
    }
#endif
}
