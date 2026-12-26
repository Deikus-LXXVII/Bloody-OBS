#include <windows.h>
#include <cguid.h>
#include <initguid.h>
#include <dshow.h>
#include <olectl.h>
#include <process.h>
#include <cstring>
#include <cwchar>
#include <initializer_list>
#include <new>
#include "vcam_shared_win.h"

DEFINE_GUID(CLSID_BloodyVirtualCamera, 0xc5a1d5b0, 0xaca1, 0x42a8, 0x89, 0x31, 0x59, 0x48, 0xf7, 0xe1, 0x12, 0xd7);

namespace {

constexpr wchar_t CAMERA_NAME[] = L"Bloody-OBS Virtual Camera";
constexpr wchar_t PIN_NAME[] = L"Capture";
constexpr uint32_t FRAME_FORMAT_BGRA8 = 1u;
constexpr uint32_t PLACEHOLDER_TEXEL = 0xff0b0a09u;
constexpr uint32_t BAR_TEXEL = 0xff000000u;
constexpr REFERENCE_TIME UNITS_PER_SECOND = 10000000;
constexpr REFERENCE_TIME DEFAULT_INTERVAL = UNITS_PER_SECOND / 30;
constexpr REFERENCE_TIME SHORTEST_INTERVAL = UNITS_PER_SECOND / 60;
constexpr REFERENCE_TIME LONGEST_INTERVAL = UNITS_PER_SECOND;
constexpr LONG SMALLEST_EDGE = 16;
constexpr long SAMPLE_BUFFERS = 3;
constexpr LONGLONG READ_PATIENCE_MS = 20;
constexpr int MAX_OFFERS = 4;

HMODULE g_module;
std::atomic<long> g_live_objects{0};

class SectionLock {
public:
    explicit SectionLock(CRITICAL_SECTION &section) : section_(section) { EnterCriticalSection(&section_); }
    ~SectionLock() { LeaveCriticalSection(&section_); }
    SectionLock(const SectionLock &) = delete;
    SectionLock &operator=(const SectionLock &) = delete;

private:
    CRITICAL_SECTION &section_;
};

template <typename T> void release(T *&object) {
    if (object != nullptr) {
        object->Release();
        object = nullptr;
    }
}

void close_handle(HANDLE &handle) {
    if (handle != nullptr) {
        CloseHandle(handle);
        handle = nullptr;
    }
}

struct FrameFormat {
    LONG width;
    LONG height;
    REFERENCE_TIME interval;

    size_t bytes() const { return static_cast<size_t>(width) * static_cast<size_t>(height) * 4u; }
};

struct FittedArea {
    uint32_t left;
    uint32_t top;
    uint32_t width;
    uint32_t height;
};

void clear_media_type(AM_MEDIA_TYPE &type) {
    CoTaskMemFree(type.pbFormat);
    release(type.pUnk);
    type = AM_MEDIA_TYPE{};
}

void delete_media_type(AM_MEDIA_TYPE *type) {
    if (type != nullptr) {
        clear_media_type(*type);
        CoTaskMemFree(type);
    }
}

HRESULT fill_media_type(const FrameFormat &format, AM_MEDIA_TYPE &type) {
    type = AM_MEDIA_TYPE{};
    auto *video = static_cast<VIDEOINFOHEADER *>(CoTaskMemAlloc(sizeof(VIDEOINFOHEADER)));
    if (video == nullptr) {
        return E_OUTOFMEMORY;
    }
    *video = VIDEOINFOHEADER{};
    video->AvgTimePerFrame = format.interval;
    uint64_t bits_per_second = format.bytes() * 8u * static_cast<uint64_t>(UNITS_PER_SECOND / format.interval);
    video->dwBitRate = bits_per_second < UINT32_MAX ? static_cast<DWORD>(bits_per_second) : UINT32_MAX;
    video->bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    video->bmiHeader.biWidth = format.width;
    video->bmiHeader.biHeight = format.height;
    video->bmiHeader.biPlanes = 1;
    video->bmiHeader.biBitCount = 32;
    video->bmiHeader.biCompression = BI_RGB;
    video->bmiHeader.biSizeImage = static_cast<DWORD>(format.bytes());
    type.majortype = MEDIATYPE_Video;
    type.subtype = MEDIASUBTYPE_RGB32;
    type.bFixedSizeSamples = TRUE;
    type.lSampleSize = static_cast<ULONG>(format.bytes());
    type.formattype = FORMAT_VideoInfo;
    type.cbFormat = sizeof(VIDEOINFOHEADER);
    type.pbFormat = reinterpret_cast<BYTE *>(video);
    return S_OK;
}

HRESULT new_media_type(const FrameFormat &format, AM_MEDIA_TYPE **out) {
    *out = static_cast<AM_MEDIA_TYPE *>(CoTaskMemAlloc(sizeof(AM_MEDIA_TYPE)));
    if (*out == nullptr) {
        return E_OUTOFMEMORY;
    }
    HRESULT result = fill_media_type(format, **out);
    if (FAILED(result)) {
        CoTaskMemFree(*out);
        *out = nullptr;
    }
    return result;
}

bool parse_media_type(const AM_MEDIA_TYPE &type, FrameFormat &out) {
    if (type.majortype != MEDIATYPE_Video || type.subtype != MEDIASUBTYPE_RGB32 || type.formattype != FORMAT_VideoInfo ||
        type.cbFormat < sizeof(VIDEOINFOHEADER) || type.pbFormat == nullptr) {
        return false;
    }
    const auto &video = *reinterpret_cast<const VIDEOINFOHEADER *>(type.pbFormat);
    const BITMAPINFOHEADER &image = video.bmiHeader;
    REFERENCE_TIME interval = video.AvgTimePerFrame > 0 ? video.AvgTimePerFrame : DEFAULT_INTERVAL;
    if (video.AvgTimePerFrame < 0 || image.biPlanes != 1 || image.biBitCount != 32 || image.biCompression != BI_RGB ||
        image.biWidth < SMALLEST_EDGE || image.biHeight < SMALLEST_EDGE || image.biWidth > static_cast<LONG>(BH_VCAM_MAX_WIDTH) ||
        image.biHeight > static_cast<LONG>(BH_VCAM_MAX_HEIGHT) || interval < SHORTEST_INTERVAL - 1 ||
        interval > LONGEST_INTERVAL) {
        return false;
    }
    out = FrameFormat{image.biWidth, image.biHeight, interval};
    return true;
}

bool request_allows_rgb32(const AM_MEDIA_TYPE &request) {
    return (request.majortype == GUID_NULL || request.majortype == MEDIATYPE_Video) &&
           (request.subtype == GUID_NULL || request.subtype == MEDIASUBTYPE_RGB32) &&
           (request.formattype == GUID_NULL || request.formattype == FORMAT_VideoInfo);
}

FittedArea fit_inside(uint32_t source_width, uint32_t source_height, uint32_t width, uint32_t height) {
    FittedArea area{0u, 0u, width, height};
    if (static_cast<uint64_t>(source_width) * height > static_cast<uint64_t>(width) * source_height) {
        area.height = static_cast<uint32_t>(static_cast<uint64_t>(width) * source_height / source_width);
        area.height = area.height > 0u ? area.height : 1u;
        area.top = (height - area.height) / 2u;
    } else {
        area.width = static_cast<uint32_t>(static_cast<uint64_t>(height) * source_width / source_height);
        area.width = area.width > 0u ? area.width : 1u;
        area.left = (width - area.width) / 2u;
    }
    return area;
}

void fill_texels(uint32_t *texels, size_t count, uint32_t texel) {
    for (size_t index = 0; index < count; ++index) {
        texels[index] = texel;
    }
}

template <typename T> const T *map_for_reading(const wchar_t *name, size_t &bytes) {
    HANDLE mapping = OpenFileMappingW(FILE_MAP_READ, FALSE, name);
    if (mapping == nullptr) {
        return nullptr;
    }
    const void *view = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0);
    CloseHandle(mapping);
    MEMORY_BASIC_INFORMATION region{};
    bytes = view != nullptr && VirtualQuery(view, &region, sizeof(region)) != 0u ? region.RegionSize : 0u;
    if (view != nullptr && bytes < sizeof(T)) {
        UnmapViewOfFile(view);
        view = nullptr;
    }
    return static_cast<const T *>(view);
}

BhVcamReader *map_reader_heartbeat() {
    HANDLE mapping = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, BH_VCAM_READER_NAME);
    if (mapping == nullptr) {
        return nullptr;
    }
    auto *heartbeat =
        static_cast<BhVcamReader *>(MapViewOfFile(mapping, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, sizeof(BhVcamReader)));
    CloseHandle(mapping);
    if (heartbeat != nullptr && (heartbeat->magic.load(std::memory_order_acquire) != BH_VCAM_MAGIC ||
                                 heartbeat->version != BH_VCAM_READER_VERSION)) {
        UnmapViewOfFile(heartbeat);
        heartbeat = nullptr;
    }
    return heartbeat;
}

struct ActiveCamera {
    uint32_t process;
    uint32_t width;
    uint32_t height;
    uint64_t generation;
};

bool process_alive(uint32_t process, HANDLE &handle) {
    if (handle == nullptr) {
        handle = OpenProcess(SYNCHRONIZE, FALSE, process);
    }
    if (handle == nullptr) {
        return GetLastError() == ERROR_ACCESS_DENIED;
    }
    return WaitForSingleObject(handle, 0) == WAIT_TIMEOUT;
}

bool read_active_camera(ActiveCamera &out) {
    size_t bytes = 0u;
    const BhVcamActive *active = map_for_reading<BhVcamActive>(BH_VCAM_ACTIVE_NAME, bytes);
    if (active == nullptr) {
        return false;
    }
    bool live = active->magic.load(std::memory_order_acquire) == BH_VCAM_MAGIC && active->version == BH_VCAM_VERSION;
    uint32_t process = active->process.load(std::memory_order_acquire);
    uint64_t generation = active->generation.load(std::memory_order_acquire);
    std::atomic_thread_fence(std::memory_order_acquire);
    out = ActiveCamera{process, active->width, active->height, generation};
    std::atomic_thread_fence(std::memory_order_acquire);
    live = live && out.process != 0u && active->magic.load(std::memory_order_acquire) == BH_VCAM_MAGIC &&
           active->process.load(std::memory_order_acquire) == out.process &&
           active->generation.load(std::memory_order_acquire) == out.generation;
    UnmapViewOfFile(active);
    return live;
}

enum class ReadOutcome { Copied, Unavailable, Torn };

class RingReader {
public:
    RingReader() = default;
    ~RingReader() { detach(); }
    RingReader(const RingReader &) = delete;
    RingReader &operator=(const RingReader &) = delete;

    ReadOutcome read(uint32_t *destination, const FrameFormat &format) {
        if (!still_attached()) {
            detach();
            if (!attach()) {
                return ReadOutcome::Unavailable;
            }
        }
        heartbeat_->heartbeat_ms.store(GetTickCount64(), std::memory_order_release);
        LARGE_INTEGER frequency;
        LARGE_INTEGER now;
        QueryPerformanceFrequency(&frequency);
        QueryPerformanceCounter(&now);
        LONGLONG give_up = now.QuadPart + frequency.QuadPart * READ_PATIENCE_MS / 1000;
        for (; now.QuadPart < give_up; QueryPerformanceCounter(&now)) {
            uint64_t began = ring_->sequence.load(std::memory_order_acquire);
            if (began == 0u) {
                return ReadOutcome::Unavailable;
            }
            if ((began & 1u) != 0u) {
                SwitchToThread();
                continue;
            }
            uint32_t front = ring_->front.load(std::memory_order_acquire) & 1u;
            const uint8_t *pixels = reinterpret_cast<const uint8_t *>(ring_) + sizeof(BhVcamRing);
            copy_upside_down(reinterpret_cast<const uint32_t *>(pixels + static_cast<size_t>(front) * buffer_bytes_), destination,
                             format);
            std::atomic_thread_fence(std::memory_order_acquire);
            uint64_t ended = ring_->sequence.load(std::memory_order_acquire);
            if (!same_publication()) {
                return ReadOutcome::Torn;
            }
            if (ended == began) {
                return ReadOutcome::Copied;
            }
        }
        return ReadOutcome::Torn;
    }

    static bool live_size(LONG &width, LONG &height) {
        ActiveCamera camera{};
        if (!read_active_camera(camera)) {
            return false;
        }
        HANDLE owner = nullptr;
        bool alive = process_alive(camera.process, owner);
        close_handle(owner);
        width = static_cast<LONG>(camera.width);
        height = static_cast<LONG>(camera.height);
        return alive && camera.width >= static_cast<uint32_t>(SMALLEST_EDGE) &&
               camera.height >= static_cast<uint32_t>(SMALLEST_EDGE) && camera.width <= BH_VCAM_MAX_WIDTH &&
               camera.height <= BH_VCAM_MAX_HEIGHT;
    }

private:
    bool same_publication() const {
        return ring_->magic.load(std::memory_order_acquire) == BH_VCAM_MAGIC &&
               ring_->generation.load(std::memory_order_acquire) == generation_;
    }

    bool still_attached() { return ring_ != nullptr && same_publication() && process_alive(process_, owner_); }

    bool attach() {
        ActiveCamera camera{};
        if (!read_active_camera(camera)) {
            return false;
        }
        wchar_t name[64];
        swprintf(name, 64, BH_VCAM_RING_PREFIX L"%lu", static_cast<unsigned long>(camera.process));
        size_t bytes = 0u;
        ring_ = map_for_reading<BhVcamRing>(name, bytes);
        if (ring_ == nullptr) {
            return false;
        }
        process_ = camera.process;
        generation_ = camera.generation;
        bool published = ring_->magic.load(std::memory_order_acquire) == BH_VCAM_MAGIC && ring_->version == BH_VCAM_VERSION;
        width_ = ring_->width;
        height_ = ring_->height;
        buffer_bytes_ = ring_->buffer_bytes;
        bool sound = published && ring_->format == FRAME_FORMAT_BGRA8 && width_ > 0u && height_ > 0u &&
                     width_ <= BH_VCAM_MAX_WIDTH && height_ <= BH_VCAM_MAX_HEIGHT && ring_->stride == width_ * 4u &&
                     buffer_bytes_ == width_ * height_ * 4u && bytes >= sizeof(BhVcamRing) + 2ull * buffer_bytes_;
        std::atomic_thread_fence(std::memory_order_acquire);
        heartbeat_ = map_reader_heartbeat();
        sound = sound && heartbeat_ != nullptr && still_attached();
        if (!sound) {
            detach();
        }
        return sound;
    }

    void detach() {
        if (ring_ != nullptr) {
            UnmapViewOfFile(ring_);
            ring_ = nullptr;
        }
        if (heartbeat_ != nullptr) {
            UnmapViewOfFile(heartbeat_);
            heartbeat_ = nullptr;
        }
        close_handle(owner_);
    }

    void copy_upside_down(const uint32_t *source, uint32_t *destination, const FrameFormat &format) const {
        auto width = static_cast<uint32_t>(format.width);
        auto height = static_cast<uint32_t>(format.height);
        if (width == width_ && height == height_) {
            for (uint32_t row = 0; row < height; ++row) {
                std::memcpy(destination + static_cast<size_t>(height - 1u - row) * width, source + static_cast<size_t>(row) * width,
                            static_cast<size_t>(width) * 4u);
            }
            return;
        }
        FittedArea area = fit_inside(width_, height_, width, height);
        fill_texels(destination, static_cast<size_t>(width) * height, BAR_TEXEL);
        for (uint32_t row = 0; row < area.height; ++row) {
            const uint32_t *from = source + static_cast<size_t>(static_cast<uint64_t>(row) * height_ / area.height) * width_;
            uint32_t *to = destination + static_cast<size_t>(height - 1u - area.top - row) * width + area.left;
            for (uint32_t column = 0; column < area.width; ++column) {
                to[column] = from[static_cast<uint64_t>(column) * width_ / area.width];
            }
        }
    }

    const BhVcamRing *ring_ = nullptr;
    BhVcamReader *heartbeat_ = nullptr;
    HANDLE owner_ = nullptr;
    uint32_t process_ = 0u;
    uint64_t generation_ = 0u;
    uint32_t width_ = 0u;
    uint32_t height_ = 0u;
    uint32_t buffer_bytes_ = 0u;
};

struct FormatOffers {
    FrameFormat formats[MAX_OFFERS];
    int count;

    void add(LONG width, LONG height) {
        for (int index = 0; index < count; ++index) {
            if (formats[index].width == width && formats[index].height == height) {
                return;
            }
        }
        formats[count++] = FrameFormat{width, height, DEFAULT_INTERVAL};
    }
};

FormatOffers standard_offers() {
    FormatOffers offers{};
    LONG width = 0;
    LONG height = 0;
    if (RingReader::live_size(width, height)) {
        offers.add(width, height);
    }
    offers.add(1920, 1080);
    offers.add(1280, 720);
    offers.add(640, 360);
    return offers;
}

class CameraFilter;

class CameraPin final : public IPin, public IAMStreamConfig, public IKsPropertySet {
public:
    explicit CameraPin(CameraFilter &filter) : filter_(filter) {}
    ~CameraPin();
    CameraPin(const CameraPin &) = delete;
    CameraPin &operator=(const CameraPin &) = delete;

    HRESULT start();
    void stop();
    void set_running(bool running);
    bool prepared() const { return stop_event_ != nullptr && run_event_ != nullptr && timer_ != nullptr; }
    void prepare();

    STDMETHODIMP QueryInterface(REFIID iid, void **out) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    STDMETHODIMP Connect(IPin *receiver, const AM_MEDIA_TYPE *requested) override;
    STDMETHODIMP ReceiveConnection(IPin *, const AM_MEDIA_TYPE *) override { return E_UNEXPECTED; }
    STDMETHODIMP Disconnect() override;
    STDMETHODIMP ConnectedTo(IPin **out) override;
    STDMETHODIMP ConnectionMediaType(AM_MEDIA_TYPE *out) override;
    STDMETHODIMP QueryPinInfo(PIN_INFO *out) override;
    STDMETHODIMP QueryDirection(PIN_DIRECTION *out) override;
    STDMETHODIMP QueryId(LPWSTR *out) override;
    STDMETHODIMP QueryAccept(const AM_MEDIA_TYPE *type) override;
    STDMETHODIMP EnumMediaTypes(IEnumMediaTypes **out) override;
    STDMETHODIMP QueryInternalConnections(IPin **, ULONG *) override { return E_NOTIMPL; }
    STDMETHODIMP EndOfStream() override { return E_UNEXPECTED; }
    STDMETHODIMP BeginFlush() override { return E_UNEXPECTED; }
    STDMETHODIMP EndFlush() override { return E_UNEXPECTED; }
    STDMETHODIMP NewSegment(REFERENCE_TIME, REFERENCE_TIME, double) override { return S_OK; }

    STDMETHODIMP SetFormat(AM_MEDIA_TYPE *type) override;
    STDMETHODIMP GetFormat(AM_MEDIA_TYPE **out) override;
    STDMETHODIMP GetNumberOfCapabilities(int *count, int *size) override;
    STDMETHODIMP GetStreamCaps(int index, AM_MEDIA_TYPE **type, BYTE *capabilities) override;

    STDMETHODIMP Set(REFGUID, DWORD, LPVOID, DWORD, LPVOID, DWORD) override { return E_NOTIMPL; }
    STDMETHODIMP Get(REFGUID set, DWORD property, LPVOID, DWORD, LPVOID data, DWORD size, DWORD *returned) override;
    STDMETHODIMP QuerySupported(REFGUID set, DWORD property, DWORD *support) override;

private:
    FormatOffers preferred_offers() const;
    HRESULT attempt_connection(IPin *receiver, const FrameFormat &format);
    HRESULT agree_on_allocator(const FrameFormat &format);
    void drop_connection();
    void stream();
    HRESULT deliver(RingReader &reader, FrameFormat &format, bool &discontinuity);
    static unsigned __stdcall stream_thread(void *pin);

    CameraFilter &filter_;
    IPin *peer_ = nullptr;
    IMemInputPin *input_ = nullptr;
    IMemAllocator *allocator_ = nullptr;
    FrameFormat connected_{};
    FrameFormat selected_{};
    bool has_selection_ = false;
    HANDLE stop_event_ = nullptr;
    HANDLE run_event_ = nullptr;
    HANDLE timer_ = nullptr;
    HANDLE thread_ = nullptr;
};

class CameraFilter final : public IBaseFilter, public IReferenceClock, public IAMFilterMiscFlags {
public:
    static HRESULT create(REFIID iid, void **out);

    CRITICAL_SECTION &section() { return section_; }
    bool stopped() const { return state_ == State_Stopped; }
    IFilterGraph *graph() const { return graph_; }
    bool stream_time(REFERENCE_TIME &out);

    STDMETHODIMP QueryInterface(REFIID iid, void **out) override;
    STDMETHODIMP_(ULONG) AddRef() override { return static_cast<ULONG>(references_.fetch_add(1) + 1); }
    STDMETHODIMP_(ULONG) Release() override;

    STDMETHODIMP GetClassID(CLSID *out) override;
    STDMETHODIMP Stop() override;
    STDMETHODIMP Pause() override;
    STDMETHODIMP Run(REFERENCE_TIME start) override;
    STDMETHODIMP GetState(DWORD, FILTER_STATE *out) override;
    STDMETHODIMP SetSyncSource(IReferenceClock *clock) override;
    STDMETHODIMP GetSyncSource(IReferenceClock **out) override;
    STDMETHODIMP EnumPins(IEnumPins **out) override;
    STDMETHODIMP FindPin(LPCWSTR id, IPin **out) override;
    STDMETHODIMP QueryFilterInfo(FILTER_INFO *out) override;
    STDMETHODIMP JoinFilterGraph(IFilterGraph *graph, LPCWSTR name) override;
    STDMETHODIMP QueryVendorInfo(LPWSTR *) override { return E_NOTIMPL; }

    STDMETHODIMP GetTime(REFERENCE_TIME *out) override { return system_clock_->GetTime(out); }
    STDMETHODIMP AdviseTime(REFERENCE_TIME base, REFERENCE_TIME offset, HEVENT event, DWORD_PTR *cookie) override {
        return system_clock_->AdviseTime(base, offset, event, cookie);
    }
    STDMETHODIMP AdvisePeriodic(REFERENCE_TIME start, REFERENCE_TIME period, HSEMAPHORE semaphore, DWORD_PTR *cookie) override {
        return system_clock_->AdvisePeriodic(start, period, semaphore, cookie);
    }
    STDMETHODIMP Unadvise(DWORD_PTR cookie) override { return system_clock_->Unadvise(cookie); }

    STDMETHODIMP_(ULONG) GetMiscFlags() override { return AM_FILTER_MISC_FLAGS_IS_SOURCE; }

private:
    CameraFilter() : pin_(*this) {
        InitializeCriticalSection(&section_);
        InitializeCriticalSection(&transition_);
        InitializeSRWLock(&clock_lock_);
        g_live_objects.fetch_add(1);
    }
    ~CameraFilter() {
        pin_.stop();
        release_clock(clock_);
        release(system_clock_);
        DeleteCriticalSection(&transition_);
        DeleteCriticalSection(&section_);
        g_live_objects.fetch_sub(1);
    }

    void release_clock(IReferenceClock *clock) {
        if (clock != static_cast<IReferenceClock *>(this)) {
            release(clock);
        }
    }

    std::atomic<long> references_{1};
    CRITICAL_SECTION transition_;
    CRITICAL_SECTION section_;
    SRWLOCK clock_lock_;
    FILTER_STATE state_ = State_Stopped;
    IFilterGraph *graph_ = nullptr;
    wchar_t name_[MAX_FILTER_NAME] = {};
    IReferenceClock *system_clock_ = nullptr;
    IReferenceClock *clock_ = nullptr;
    REFERENCE_TIME started_at_ = 0;
    CameraPin pin_;
};

class MediaTypeEnumerator final : public IEnumMediaTypes {
public:
    MediaTypeEnumerator(IUnknown *owner, const FormatOffers &offers, int position)
        : owner_(owner), offers_(offers), position_(position) {
        owner_->AddRef();
        g_live_objects.fetch_add(1);
    }

    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = iid == IID_IUnknown || iid == IID_IEnumMediaTypes ? static_cast<IEnumMediaTypes *>(this) : nullptr;
        if (*out == nullptr) {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return static_cast<ULONG>(references_.fetch_add(1) + 1); }
    STDMETHODIMP_(ULONG) Release() override {
        long left = references_.fetch_sub(1) - 1;
        if (left == 0) {
            delete this;
        }
        return static_cast<ULONG>(left);
    }
    STDMETHODIMP Next(ULONG wanted, AM_MEDIA_TYPE **types, ULONG *fetched) override {
        if (types == nullptr || (fetched == nullptr && wanted != 1u)) {
            return E_POINTER;
        }
        ULONG given = 0u;
        while (given < wanted && position_ < offers_.count) {
            HRESULT result = new_media_type(offers_.formats[position_], &types[given]);
            if (FAILED(result)) {
                while (given > 0u) {
                    delete_media_type(types[--given]);
                }
                return result;
            }
            ++given;
            ++position_;
        }
        if (fetched != nullptr) {
            *fetched = given;
        }
        return given == wanted ? S_OK : S_FALSE;
    }
    STDMETHODIMP Skip(ULONG count) override {
        auto left = static_cast<ULONG>(offers_.count - position_);
        position_ += static_cast<int>(count < left ? count : left);
        return count <= left ? S_OK : S_FALSE;
    }
    STDMETHODIMP Reset() override {
        position_ = 0;
        return S_OK;
    }
    STDMETHODIMP Clone(IEnumMediaTypes **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = new (std::nothrow) MediaTypeEnumerator(owner_, offers_, position_);
        return *out != nullptr ? S_OK : E_OUTOFMEMORY;
    }

private:
    ~MediaTypeEnumerator() {
        owner_->Release();
        g_live_objects.fetch_sub(1);
    }

    std::atomic<long> references_{1};
    IUnknown *owner_;
    FormatOffers offers_;
    int position_;
};

class PinEnumerator final : public IEnumPins {
public:
    PinEnumerator(IPin *pin, bool finished) : pin_(pin), finished_(finished) {
        pin_->AddRef();
        g_live_objects.fetch_add(1);
    }

    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = iid == IID_IUnknown || iid == IID_IEnumPins ? static_cast<IEnumPins *>(this) : nullptr;
        if (*out == nullptr) {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return static_cast<ULONG>(references_.fetch_add(1) + 1); }
    STDMETHODIMP_(ULONG) Release() override {
        long left = references_.fetch_sub(1) - 1;
        if (left == 0) {
            delete this;
        }
        return static_cast<ULONG>(left);
    }
    STDMETHODIMP Next(ULONG wanted, IPin **pins, ULONG *fetched) override {
        if (pins == nullptr || (fetched == nullptr && wanted != 1u)) {
            return E_POINTER;
        }
        ULONG given = 0u;
        if (wanted > 0u && !finished_) {
            pin_->AddRef();
            pins[0] = pin_;
            finished_ = true;
            given = 1u;
        }
        if (fetched != nullptr) {
            *fetched = given;
        }
        return given == wanted ? S_OK : S_FALSE;
    }
    STDMETHODIMP Skip(ULONG count) override {
        ULONG left = finished_ ? 0u : 1u;
        finished_ = finished_ || count > 0u;
        return count <= left ? S_OK : S_FALSE;
    }
    STDMETHODIMP Reset() override {
        finished_ = false;
        return S_OK;
    }
    STDMETHODIMP Clone(IEnumPins **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = new (std::nothrow) PinEnumerator(pin_, finished_);
        return *out != nullptr ? S_OK : E_OUTOFMEMORY;
    }

private:
    ~PinEnumerator() {
        pin_->Release();
        g_live_objects.fetch_sub(1);
    }

    std::atomic<long> references_{1};
    IPin *pin_;
    bool finished_;
};

CameraPin::~CameraPin() {
    drop_connection();
    close_handle(stop_event_);
    close_handle(run_event_);
    close_handle(timer_);
}

void CameraPin::prepare() {
    stop_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    run_event_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    timer_ = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (timer_ == nullptr) {
        timer_ = CreateWaitableTimerW(nullptr, FALSE, nullptr);
    }
}

HRESULT CameraPin::start() {
    if (peer_ == nullptr || thread_ != nullptr) {
        return S_OK;
    }
    HRESULT result = allocator_->Commit();
    if (FAILED(result)) {
        return result;
    }
    ResetEvent(stop_event_);
    thread_ = reinterpret_cast<HANDLE>(_beginthreadex(nullptr, 0, stream_thread, this, 0, nullptr));
    if (thread_ == nullptr) {
        allocator_->Decommit();
        return E_OUTOFMEMORY;
    }
    return S_OK;
}

void CameraPin::stop() {
    if (thread_ == nullptr) {
        return;
    }
    SetEvent(stop_event_);
    allocator_->Decommit();
    WaitForSingleObject(thread_, INFINITE);
    close_handle(thread_);
}

void CameraPin::set_running(bool running) {
    if (running) {
        SetEvent(run_event_);
    } else {
        ResetEvent(run_event_);
    }
}

unsigned __stdcall CameraPin::stream_thread(void *pin) {
    static_cast<CameraPin *>(pin)->stream();
    return 0u;
}

void CameraPin::stream() {
    RingReader reader;
    FrameFormat format = connected_;
    bool discontinuity = true;
    HANDLE resumed[] = {stop_event_, run_event_};
    HANDLE paced[] = {stop_event_, timer_};
    LARGE_INTEGER frequency;
    LARGE_INTEGER now;
    QueryPerformanceFrequency(&frequency);
    auto ticks_per_frame = static_cast<LONGLONG>(static_cast<double>(format.interval) * static_cast<double>(frequency.QuadPart) /
                                                 static_cast<double>(UNITS_PER_SECOND));
    QueryPerformanceCounter(&now);
    LONGLONG due = now.QuadPart;
    for (;;) {
        if (WaitForSingleObject(run_event_, 0) != WAIT_OBJECT_0) {
            discontinuity = true;
        }
        if (WaitForMultipleObjects(2, resumed, FALSE, INFINITE) != WAIT_OBJECT_0 + 1u || FAILED(deliver(reader, format, discontinuity))) {
            return;
        }
        QueryPerformanceCounter(&now);
        due = due + ticks_per_frame > now.QuadPart ? due + ticks_per_frame : now.QuadPart;
        LARGE_INTEGER delay;
        delay.QuadPart = -((due - now.QuadPart) * UNITS_PER_SECOND / frequency.QuadPart);
        if (delay.QuadPart < 0 && (!SetWaitableTimer(timer_, &delay, 0, nullptr, nullptr, FALSE) ||
                                   WaitForMultipleObjects(2, paced, FALSE, INFINITE) != WAIT_OBJECT_0 + 1u)) {
            return;
        }
    }
}

HRESULT CameraPin::deliver(RingReader &reader, FrameFormat &format, bool &discontinuity) {
    IMediaSample *sample = nullptr;
    HRESULT result = allocator_->GetBuffer(&sample, nullptr, nullptr, 0);
    if (FAILED(result)) {
        return result;
    }
    bool renegotiated = false;
    AM_MEDIA_TYPE *changed = nullptr;
    if (sample->GetMediaType(&changed) == S_OK) {
        FrameFormat requested{};
        if (parse_media_type(*changed, requested)) {
            requested.interval = format.interval;
            format = requested;
            renegotiated = true;
        }
        delete_media_type(changed);
    }
    BYTE *bytes = nullptr;
    result = sample->GetPointer(&bytes);
    if (SUCCEEDED(result) && static_cast<size_t>(sample->GetSize()) < format.bytes()) {
        result = VFW_E_BUFFER_OVERFLOW;
    }
    if (SUCCEEDED(result) && renegotiated) {
        SectionLock lock(filter_.section());
        connected_ = format;
    }
    ReadOutcome outcome = ReadOutcome::Torn;
    if (SUCCEEDED(result)) {
        auto *texels = reinterpret_cast<uint32_t *>(bytes);
        outcome = reader.read(texels, format);
        if (outcome == ReadOutcome::Unavailable) {
            fill_texels(texels, format.bytes() / 4u, PLACEHOLDER_TEXEL);
        }
    }
    if (SUCCEEDED(result) && outcome != ReadOutcome::Torn) {
        REFERENCE_TIME start = 0;
        if (filter_.stream_time(start)) {
            REFERENCE_TIME end = start + format.interval;
            sample->SetTime(&start, &end);
        } else {
            sample->SetTime(nullptr, nullptr);
        }
        sample->SetActualDataLength(static_cast<long>(format.bytes()));
        sample->SetSyncPoint(TRUE);
        sample->SetPreroll(FALSE);
        sample->SetDiscontinuity(discontinuity ? TRUE : FALSE);
        result = input_->Receive(sample);
        discontinuity = false;
        result = result == S_FALSE ? E_ABORT : result;
    }
    sample->Release();
    return result;
}

STDMETHODIMP CameraPin::QueryInterface(REFIID iid, void **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = nullptr;
    if (iid == IID_IUnknown || iid == IID_IPin) {
        *out = static_cast<IPin *>(this);
    } else if (iid == IID_IAMStreamConfig) {
        *out = static_cast<IAMStreamConfig *>(this);
    } else if (iid == IID_IKsPropertySet) {
        *out = static_cast<IKsPropertySet *>(this);
    }
    if (*out == nullptr) {
        return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
}

STDMETHODIMP_(ULONG) CameraPin::AddRef() { return filter_.AddRef(); }

STDMETHODIMP_(ULONG) CameraPin::Release() { return filter_.Release(); }

FormatOffers CameraPin::preferred_offers() const {
    if (!has_selection_) {
        return standard_offers();
    }
    FormatOffers offers{};
    offers.formats[0] = selected_;
    offers.count = 1;
    return offers;
}

void CameraPin::drop_connection() {
    release(allocator_);
    release(input_);
    release(peer_);
}

HRESULT CameraPin::agree_on_allocator(const FrameFormat &format) {
    ALLOCATOR_PROPERTIES wanted{};
    if (FAILED(input_->GetAllocatorRequirements(&wanted))) {
        wanted = ALLOCATOR_PROPERTIES{};
    }
    wanted.cBuffers = wanted.cBuffers > SAMPLE_BUFFERS ? wanted.cBuffers : SAMPLE_BUFFERS;
    wanted.cbAlign = wanted.cbAlign > 0 ? wanted.cbAlign : 1;
    auto frame_bytes = static_cast<long>(format.bytes());
    wanted.cbBuffer = wanted.cbBuffer > frame_bytes ? wanted.cbBuffer : frame_bytes;
    for (bool from_peer : {true, false}) {
        HRESULT result = from_peer ? input_->GetAllocator(&allocator_)
                                   : CoCreateInstance(CLSID_MemoryAllocator, nullptr, CLSCTX_INPROC_SERVER, IID_IMemAllocator,
                                                      reinterpret_cast<void **>(&allocator_));
        ALLOCATOR_PROPERTIES actual{};
        if (SUCCEEDED(result)) {
            result = allocator_->SetProperties(&wanted, &actual);
        }
        if (SUCCEEDED(result) && actual.cbBuffer >= frame_bytes && SUCCEEDED(input_->NotifyAllocator(allocator_, FALSE))) {
            return S_OK;
        }
        release(allocator_);
    }
    return VFW_E_NO_ALLOCATOR;
}

HRESULT CameraPin::attempt_connection(IPin *receiver, const FrameFormat &format) {
    AM_MEDIA_TYPE type;
    HRESULT result = fill_media_type(format, type);
    if (FAILED(result)) {
        return result;
    }
    receiver->AddRef();
    peer_ = receiver;
    connected_ = format;
    result = receiver->QueryInterface(IID_IMemInputPin, reinterpret_cast<void **>(&input_));
    if (FAILED(result)) {
        result = VFW_E_NO_TRANSPORT;
    } else {
        result = receiver->ReceiveConnection(this, &type);
        if (SUCCEEDED(result)) {
            result = agree_on_allocator(format);
            if (FAILED(result)) {
                receiver->Disconnect();
            }
        }
    }
    clear_media_type(type);
    if (FAILED(result)) {
        drop_connection();
    }
    return result;
}

STDMETHODIMP CameraPin::Connect(IPin *receiver, const AM_MEDIA_TYPE *requested) {
    if (receiver == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(filter_.section());
    if (peer_ != nullptr) {
        return VFW_E_ALREADY_CONNECTED;
    }
    if (!filter_.stopped()) {
        return VFW_E_NOT_STOPPED;
    }
    PIN_DIRECTION direction = PINDIR_OUTPUT;
    if (FAILED(receiver->QueryDirection(&direction)) || direction != PINDIR_INPUT) {
        return VFW_E_INVALID_DIRECTION;
    }
    FormatOffers offers = preferred_offers();
    if (requested != nullptr) {
        FrameFormat exact{};
        if (parse_media_type(*requested, exact)) {
            offers.formats[0] = exact;
            offers.count = 1;
        } else if (requested->pbFormat != nullptr || !request_allows_rgb32(*requested)) {
            return VFW_E_TYPE_NOT_ACCEPTED;
        }
    }
    HRESULT result = VFW_E_NO_ACCEPTABLE_TYPES;
    for (int index = 0; index < offers.count && FAILED(result) && result != VFW_E_NO_TRANSPORT; ++index) {
        result = attempt_connection(receiver, offers.formats[index]);
    }
    return result;
}

STDMETHODIMP CameraPin::Disconnect() {
    SectionLock lock(filter_.section());
    if (!filter_.stopped()) {
        return VFW_E_NOT_STOPPED;
    }
    if (peer_ == nullptr) {
        return S_FALSE;
    }
    drop_connection();
    return S_OK;
}

STDMETHODIMP CameraPin::ConnectedTo(IPin **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(filter_.section());
    *out = peer_;
    if (peer_ == nullptr) {
        return VFW_E_NOT_CONNECTED;
    }
    peer_->AddRef();
    return S_OK;
}

STDMETHODIMP CameraPin::ConnectionMediaType(AM_MEDIA_TYPE *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(filter_.section());
    if (peer_ == nullptr) {
        *out = AM_MEDIA_TYPE{};
        return VFW_E_NOT_CONNECTED;
    }
    return fill_media_type(connected_, *out);
}

STDMETHODIMP CameraPin::QueryPinInfo(PIN_INFO *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    out->pFilter = &filter_;
    filter_.AddRef();
    out->dir = PINDIR_OUTPUT;
    wcscpy_s(out->achName, PIN_NAME);
    return S_OK;
}

STDMETHODIMP CameraPin::QueryDirection(PIN_DIRECTION *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = PINDIR_OUTPUT;
    return S_OK;
}

STDMETHODIMP CameraPin::QueryId(LPWSTR *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = static_cast<LPWSTR>(CoTaskMemAlloc(sizeof(PIN_NAME)));
    if (*out == nullptr) {
        return E_OUTOFMEMORY;
    }
    std::memcpy(*out, PIN_NAME, sizeof(PIN_NAME));
    return S_OK;
}

STDMETHODIMP CameraPin::QueryAccept(const AM_MEDIA_TYPE *type) {
    FrameFormat format{};
    return type != nullptr && parse_media_type(*type, format) ? S_OK : S_FALSE;
}

STDMETHODIMP CameraPin::EnumMediaTypes(IEnumMediaTypes **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(filter_.section());
    *out = new (std::nothrow) MediaTypeEnumerator(static_cast<IPin *>(this), preferred_offers(), 0);
    return *out != nullptr ? S_OK : E_OUTOFMEMORY;
}

STDMETHODIMP CameraPin::SetFormat(AM_MEDIA_TYPE *type) {
    FrameFormat format{};
    if (type != nullptr && !parse_media_type(*type, format)) {
        return VFW_E_INVALIDMEDIATYPE;
    }
    IFilterGraph *graph = nullptr;
    FrameFormat previous{};
    bool had_selection = false;
    {
        SectionLock lock(filter_.section());
        if (!filter_.stopped()) {
            return VFW_E_NOT_STOPPED;
        }
        previous = selected_;
        had_selection = has_selection_;
        selected_ = format;
        has_selection_ = type != nullptr;
        if (has_selection_ && peer_ != nullptr && filter_.graph() != nullptr) {
            graph = filter_.graph();
            graph->AddRef();
        }
    }
    HRESULT result = graph != nullptr ? graph->Reconnect(this) : S_OK;
    release(graph);
    if (FAILED(result)) {
        SectionLock lock(filter_.section());
        selected_ = previous;
        has_selection_ = had_selection;
    }
    return result;
}

STDMETHODIMP CameraPin::GetFormat(AM_MEDIA_TYPE **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(filter_.section());
    return new_media_type(peer_ != nullptr ? connected_ : preferred_offers().formats[0], out);
}

STDMETHODIMP CameraPin::GetNumberOfCapabilities(int *count, int *size) {
    if (count == nullptr || size == nullptr) {
        return E_POINTER;
    }
    *count = standard_offers().count;
    *size = sizeof(VIDEO_STREAM_CONFIG_CAPS);
    return S_OK;
}

STDMETHODIMP CameraPin::GetStreamCaps(int index, AM_MEDIA_TYPE **type, BYTE *capabilities) {
    if (type == nullptr || capabilities == nullptr) {
        return E_POINTER;
    }
    FormatOffers offers = standard_offers();
    if (index < 0) {
        return E_INVALIDARG;
    }
    if (index >= offers.count) {
        return S_FALSE;
    }
    const FrameFormat &format = offers.formats[index];
    SIZE size{format.width, format.height};
    VIDEO_STREAM_CONFIG_CAPS caps{};
    caps.guid = FORMAT_VideoInfo;
    caps.InputSize = size;
    caps.MinCroppingSize = size;
    caps.MaxCroppingSize = size;
    caps.CropGranularityX = 1;
    caps.CropGranularityY = 1;
    caps.CropAlignX = 1;
    caps.CropAlignY = 1;
    caps.MinOutputSize = size;
    caps.MaxOutputSize = size;
    caps.OutputGranularityX = 1;
    caps.OutputGranularityY = 1;
    caps.MinFrameInterval = SHORTEST_INTERVAL;
    caps.MaxFrameInterval = LONGEST_INTERVAL;
    auto frame_bits = static_cast<uint64_t>(format.bytes()) * 8u;
    uint64_t fastest_bits = frame_bits * static_cast<uint64_t>(UNITS_PER_SECOND / SHORTEST_INTERVAL);
    caps.MinBitsPerSecond = static_cast<LONG>(frame_bits);
    caps.MaxBitsPerSecond = fastest_bits < MAXLONG ? static_cast<LONG>(fastest_bits) : MAXLONG;
    std::memcpy(capabilities, &caps, sizeof(caps));
    return new_media_type(format, type);
}

STDMETHODIMP CameraPin::Get(REFGUID set, DWORD property, LPVOID, DWORD, LPVOID data, DWORD size, DWORD *returned) {
    if (set != AMPROPSETID_Pin) {
        return E_PROP_SET_UNSUPPORTED;
    }
    if (property != AMPROPERTY_PIN_CATEGORY) {
        return E_PROP_ID_UNSUPPORTED;
    }
    if (data == nullptr && returned == nullptr) {
        return E_POINTER;
    }
    if (returned != nullptr) {
        *returned = sizeof(GUID);
    }
    if (data == nullptr) {
        return S_OK;
    }
    if (size < sizeof(GUID)) {
        return E_UNEXPECTED;
    }
    std::memcpy(data, &PIN_CATEGORY_CAPTURE, sizeof(GUID));
    return S_OK;
}

STDMETHODIMP CameraPin::QuerySupported(REFGUID set, DWORD property, DWORD *support) {
    if (set != AMPROPSETID_Pin) {
        return E_PROP_SET_UNSUPPORTED;
    }
    if (property != AMPROPERTY_PIN_CATEGORY) {
        return E_PROP_ID_UNSUPPORTED;
    }
    if (support != nullptr) {
        *support = KSPROPERTY_SUPPORT_GET;
    }
    return S_OK;
}

HRESULT CameraFilter::create(REFIID iid, void **out) {
    auto *filter = new (std::nothrow) CameraFilter();
    if (filter == nullptr) {
        return E_OUTOFMEMORY;
    }
    filter->pin_.prepare();
    HRESULT result = filter->pin_.prepared()
                         ? CoCreateInstance(CLSID_SystemClock, nullptr, CLSCTX_INPROC_SERVER, IID_IReferenceClock,
                                            reinterpret_cast<void **>(&filter->system_clock_))
                         : E_OUTOFMEMORY;
    if (SUCCEEDED(result)) {
        result = filter->QueryInterface(iid, out);
    }
    filter->Release();
    return result;
}

bool CameraFilter::stream_time(REFERENCE_TIME &out) {
    AcquireSRWLockShared(&clock_lock_);
    REFERENCE_TIME now = 0;
    bool timed = clock_ != nullptr && SUCCEEDED(clock_->GetTime(&now));
    out = now > started_at_ ? now - started_at_ : 0;
    ReleaseSRWLockShared(&clock_lock_);
    return timed;
}

STDMETHODIMP CameraFilter::QueryInterface(REFIID iid, void **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = nullptr;
    if (iid == IID_IUnknown || iid == IID_IPersist || iid == IID_IMediaFilter || iid == IID_IBaseFilter) {
        *out = static_cast<IBaseFilter *>(this);
    } else if (iid == IID_IReferenceClock) {
        *out = static_cast<IReferenceClock *>(this);
    } else if (iid == IID_IAMFilterMiscFlags) {
        *out = static_cast<IAMFilterMiscFlags *>(this);
    }
    if (*out == nullptr) {
        return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
}

STDMETHODIMP_(ULONG) CameraFilter::Release() {
    long left = references_.fetch_sub(1) - 1;
    if (left == 0) {
        delete this;
    }
    return static_cast<ULONG>(left);
}

STDMETHODIMP CameraFilter::GetClassID(CLSID *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = CLSID_BloodyVirtualCamera;
    return S_OK;
}

STDMETHODIMP CameraFilter::Stop() {
    SectionLock transition(transition_);
    {
        SectionLock lock(section_);
        pin_.set_running(false);
    }
    pin_.stop();
    SectionLock lock(section_);
    state_ = State_Stopped;
    return S_OK;
}

STDMETHODIMP CameraFilter::Pause() {
    SectionLock transition(transition_);
    SectionLock lock(section_);
    pin_.set_running(false);
    HRESULT result = pin_.start();
    if (SUCCEEDED(result)) {
        state_ = State_Paused;
    }
    return result;
}

STDMETHODIMP CameraFilter::Run(REFERENCE_TIME start) {
    SectionLock transition(transition_);
    SectionLock lock(section_);
    AcquireSRWLockExclusive(&clock_lock_);
    started_at_ = start;
    ReleaseSRWLockExclusive(&clock_lock_);
    HRESULT result = pin_.start();
    if (SUCCEEDED(result)) {
        pin_.set_running(true);
        state_ = State_Running;
    }
    return result;
}

STDMETHODIMP CameraFilter::GetState(DWORD, FILTER_STATE *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(section_);
    *out = state_;
    return state_ == State_Paused ? VFW_S_CANT_CUE : S_OK;
}

STDMETHODIMP CameraFilter::SetSyncSource(IReferenceClock *clock) {
    if (clock != nullptr && clock != static_cast<IReferenceClock *>(this)) {
        clock->AddRef();
    }
    AcquireSRWLockExclusive(&clock_lock_);
    IReferenceClock *replaced = clock_;
    clock_ = clock;
    ReleaseSRWLockExclusive(&clock_lock_);
    release_clock(replaced);
    return S_OK;
}

STDMETHODIMP CameraFilter::GetSyncSource(IReferenceClock **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    AcquireSRWLockShared(&clock_lock_);
    *out = clock_;
    if (clock_ != nullptr) {
        clock_->AddRef();
    }
    ReleaseSRWLockShared(&clock_lock_);
    return S_OK;
}

STDMETHODIMP CameraFilter::EnumPins(IEnumPins **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = new (std::nothrow) PinEnumerator(&pin_, false);
    return *out != nullptr ? S_OK : E_OUTOFMEMORY;
}

STDMETHODIMP CameraFilter::FindPin(LPCWSTR id, IPin **out) {
    if (id == nullptr || out == nullptr) {
        return E_POINTER;
    }
    *out = std::wcscmp(id, PIN_NAME) == 0 ? &pin_ : nullptr;
    if (*out == nullptr) {
        return VFW_E_NOT_FOUND;
    }
    (*out)->AddRef();
    return S_OK;
}

STDMETHODIMP CameraFilter::QueryFilterInfo(FILTER_INFO *out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    SectionLock lock(section_);
    wcscpy_s(out->achName, name_);
    out->pGraph = graph_;
    if (graph_ != nullptr) {
        graph_->AddRef();
    }
    return S_OK;
}

STDMETHODIMP CameraFilter::JoinFilterGraph(IFilterGraph *graph, LPCWSTR name) {
    SectionLock lock(section_);
    graph_ = graph;
    wcsncpy_s(name_, name != nullptr ? name : L"", _TRUNCATE);
    return S_OK;
}

class CameraFactory final : public IClassFactory {
public:
    STDMETHODIMP QueryInterface(REFIID iid, void **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = iid == IID_IUnknown || iid == IID_IClassFactory ? static_cast<IClassFactory *>(this) : nullptr;
        if (*out == nullptr) {
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    STDMETHODIMP_(ULONG) AddRef() override { return static_cast<ULONG>(g_live_objects.fetch_add(1) + 1); }
    STDMETHODIMP_(ULONG) Release() override { return static_cast<ULONG>(g_live_objects.fetch_sub(1) - 1); }
    STDMETHODIMP CreateInstance(IUnknown *outer, REFIID iid, void **out) override {
        if (out == nullptr) {
            return E_POINTER;
        }
        *out = nullptr;
        return outer != nullptr ? CLASS_E_NOAGGREGATION : CameraFilter::create(iid, out);
    }
    STDMETHODIMP LockServer(BOOL lock) override {
        g_live_objects.fetch_add(lock ? 1 : -1);
        return S_OK;
    }
};

CameraFactory g_factory;

enum class RegistrationScope { Machine, CurrentUser };

class ComApartment {
public:
    ComApartment() : result_(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)) {}
    ~ComApartment() {
        if (SUCCEEDED(result_)) {
            CoUninitialize();
        }
    }
    ComApartment(const ComApartment &) = delete;
    ComApartment &operator=(const ComApartment &) = delete;

private:
    HRESULT result_;
};

class ClassesRoot {
public:
    explicit ClassesRoot(RegistrationScope scope) : redirected_(scope == RegistrationScope::CurrentUser) {
        HKEY hive = redirected_ ? HKEY_CURRENT_USER : HKEY_LOCAL_MACHINE;
        status_ = RegCreateKeyExW(hive, L"Software\\Classes", 0, nullptr, 0, KEY_WRITE, nullptr, &key_, nullptr);
    }
    ~ClassesRoot() {
        if (key_ != nullptr) {
            RegCloseKey(key_);
        }
    }
    ClassesRoot(const ClassesRoot &) = delete;
    ClassesRoot &operator=(const ClassesRoot &) = delete;

    HRESULT status() const { return HRESULT_FROM_WIN32(status_); }
    HKEY key() const { return key_; }
    HRESULT redirect() const {
        return redirected_ ? HRESULT_FROM_WIN32(RegOverridePredefKey(HKEY_CLASSES_ROOT, key_)) : S_OK;
    }
    void restore() const {
        if (redirected_) {
            RegOverridePredefKey(HKEY_CLASSES_ROOT, nullptr);
        }
    }

private:
    bool redirected_;
    LSTATUS status_ = ERROR_SUCCESS;
    HKEY key_ = nullptr;
};

HRESULT write_text(HKEY root, const wchar_t *path, const wchar_t *name, const wchar_t *text) {
    auto bytes = static_cast<DWORD>((std::wcslen(text) + 1u) * sizeof(wchar_t));
    return HRESULT_FROM_WIN32(RegSetKeyValueW(root, path, name, REG_SZ, text, bytes));
}

HRESULT class_key_path(wchar_t (&path)[128]) {
    wchar_t clsid[64];
    if (StringFromGUID2(CLSID_BloodyVirtualCamera, clsid, 64) == 0) {
        return E_FAIL;
    }
    swprintf(path, 128, L"CLSID\\%ls", clsid);
    return S_OK;
}

HRESULT write_class(HKEY root) {
    wchar_t library[MAX_PATH];
    DWORD length = GetModuleFileNameW(g_module, library, MAX_PATH);
    if (length == 0u || length >= MAX_PATH) {
        return HRESULT_FROM_WIN32(ERROR_FILENAME_EXCED_RANGE);
    }
    wchar_t path[128];
    HRESULT result = class_key_path(path);
    if (SUCCEEDED(result)) {
        result = write_text(root, path, nullptr, CAMERA_NAME);
    }
    if (SUCCEEDED(result)) {
        wcscat_s(path, L"\\InprocServer32");
        result = write_text(root, path, nullptr, library);
    }
    if (SUCCEEDED(result)) {
        result = write_text(root, path, L"ThreadingModel", L"Both");
    }
    return result;
}

HRESULT erase_class(HKEY root) {
    wchar_t path[128];
    HRESULT result = class_key_path(path);
    if (FAILED(result)) {
        return result;
    }
    LSTATUS status = RegDeleteTreeW(root, path);
    return status == ERROR_FILE_NOT_FOUND ? S_OK : HRESULT_FROM_WIN32(status);
}

HRESULT open_mapper(IFilterMapper2 **mapper) {
    return CoCreateInstance(CLSID_FilterMapper2, nullptr, CLSCTX_INPROC_SERVER, IID_IFilterMapper2,
                            reinterpret_cast<void **>(mapper));
}

HRESULT list_camera(IFilterMapper2 *mapper) {
    REGPINTYPES type{&MEDIATYPE_Video, &MEDIASUBTYPE_RGB32};
    wchar_t pin_name[] = L"Capture";
    REGFILTERPINS pin{};
    pin.strName = pin_name;
    pin.bOutput = TRUE;
    pin.clsConnectsToFilter = &CLSID_NULL;
    pin.nMediaTypes = 1u;
    pin.lpMediaType = &type;
    REGFILTER2 filter{};
    filter.dwVersion = 1u;
    filter.dwMerit = MERIT_DO_NOT_USE;
    filter.cPins = 1u;
    filter.rgPins = &pin;
    IMoniker *moniker = nullptr;
    HRESULT result = mapper->RegisterFilter(CLSID_BloodyVirtualCamera, CAMERA_NAME, &moniker, &CLSID_VideoInputDeviceCategory,
                                            nullptr, &filter);
    release(moniker);
    return result;
}

HRESULT unlist_camera(IFilterMapper2 *mapper) {
    HRESULT result = mapper->UnregisterFilter(&CLSID_VideoInputDeviceCategory, nullptr, CLSID_BloodyVirtualCamera);
    bool already_absent = result == S_FALSE || result == VFW_E_NOT_FOUND || result == HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
    return already_absent ? S_OK : result;
}

HRESULT uninstall(RegistrationScope scope) {
    ComApartment apartment;
    ClassesRoot classes(scope);
    IFilterMapper2 *mapper = nullptr;
    HRESULT result = classes.status();
    if (SUCCEEDED(result)) {
        result = open_mapper(&mapper);
    }
    if (SUCCEEDED(result)) {
        result = classes.redirect();
        if (SUCCEEDED(result)) {
            result = unlist_camera(mapper);
            classes.restore();
        }
    }
    release(mapper);
    HRESULT erased = classes.key() != nullptr ? erase_class(classes.key()) : S_OK;
    return FAILED(result) ? result : erased;
}

HRESULT install(RegistrationScope scope) {
    HRESULT result = E_FAIL;
    {
        ComApartment apartment;
        ClassesRoot classes(scope);
        IFilterMapper2 *mapper = nullptr;
        result = classes.status();
        if (SUCCEEDED(result)) {
            result = open_mapper(&mapper);
        }
        if (SUCCEEDED(result)) {
            result = write_class(classes.key());
        }
        if (SUCCEEDED(result)) {
            result = classes.redirect();
            if (SUCCEEDED(result)) {
                result = list_camera(mapper);
                classes.restore();
            }
        }
        release(mapper);
    }
    if (FAILED(result)) {
        uninstall(scope);
    }
    return result;
}

}

BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_module = module;
        DisableThreadLibraryCalls(module);
    }
    return TRUE;
}

STDAPI DllGetClassObject(REFCLSID clsid, REFIID iid, void **out) {
    if (out == nullptr) {
        return E_POINTER;
    }
    *out = nullptr;
    return clsid == CLSID_BloodyVirtualCamera ? g_factory.QueryInterface(iid, out) : CLASS_E_CLASSNOTAVAILABLE;
}

STDAPI DllCanUnloadNow() { return g_live_objects.load() == 0 ? S_OK : S_FALSE; }

STDAPI DllRegisterServer() { return install(RegistrationScope::Machine); }

STDAPI DllUnregisterServer() { return uninstall(RegistrationScope::Machine); }

STDAPI DllInstall(BOOL installing, LPCWSTR scope_name) {
    bool user = scope_name != nullptr && _wcsicmp(scope_name, L"user") == 0;
    if (!user && scope_name != nullptr && scope_name[0] != L'\0') {
        return E_INVALIDARG;
    }
    RegistrationScope scope = user ? RegistrationScope::CurrentUser : RegistrationScope::Machine;
    return installing ? install(scope) : uninstall(scope);
}
