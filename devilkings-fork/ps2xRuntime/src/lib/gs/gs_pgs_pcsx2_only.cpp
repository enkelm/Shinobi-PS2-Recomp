// LOCAL PATCH (macOS Metal): dispatch facade forwarding ps2x::pgs::* directly to ps2x::pcsx2gs::*
// when building without paraLLEl-GS (Vulkan), so macOS uses PCSX2's native Metal GS bridge cleanly.
#include "runtime/gs/gs_pgs.h"

namespace ps2x::pcsx2gs
{
    bool wanted();
    bool active();
    bool exclusive();
    void setRegisters(GSRegisters *regs);
    void gifTransfer(uint32_t path, const uint8_t *data, uint32_t sizeBytes);
    void vsync();
    bool takeFrame(std::vector<uint8_t> &rgba, uint32_t &width, uint32_t &height, bool &field);
    bool takeMetalFrame(void *&mtlTexture, void *&mtlSharedEvent, uint64_t &signalValue, uint32_t &width,
                        uint32_t &height, uint64_t &sequence);
    void frameStats(uint64_t &produced, uint64_t &dropped, uint64_t &waiting);
    bool readVram(uint8_t *dst, uint32_t sizeBytes);
    bool readLocalToHost(uint8_t *dst, uint32_t byteCount, uint64_t bitbltbuf, uint64_t trxpos, uint64_t trxreg);
    void resetGs();
    void shutdown();
}

namespace ps2x::pgs
{
    bool active() { return ps2x::pcsx2gs::wanted() && ps2x::pcsx2gs::active(); }
    bool exclusive() { return ps2x::pcsx2gs::wanted() && ps2x::pcsx2gs::exclusive(); }
    void setRegisters(GSRegisters *regs) { ps2x::pcsx2gs::setRegisters(regs); }
    void gifTransfer(uint32_t path, const uint8_t *data, uint32_t sizeBytes)
    {
        if (ps2x::pcsx2gs::wanted())
            ps2x::pcsx2gs::gifTransfer(path, data, sizeBytes);
    }
    void vsync()
    {
        if (ps2x::pcsx2gs::wanted())
            ps2x::pcsx2gs::vsync();
    }
    bool takeFrame(std::vector<uint8_t> &rgba, uint32_t &width, uint32_t &height, bool &field)
    {
        return ps2x::pcsx2gs::wanted() && ps2x::pcsx2gs::takeFrame(rgba, width, height, field);
    }
    bool takeMetalFrame(void *&mtlTexture, void *&mtlSharedEvent, uint64_t &signalValue, uint32_t &width,
                        uint32_t &height, uint64_t &sequence)
    {
        return ps2x::pcsx2gs::wanted() &&
               ps2x::pcsx2gs::takeMetalFrame(mtlTexture, mtlSharedEvent, signalValue, width, height, sequence);
    }
    void frameStats(uint64_t &produced, uint64_t &dropped, uint64_t &waiting)
    {
        if (ps2x::pcsx2gs::wanted())
            ps2x::pcsx2gs::frameStats(produced, dropped, waiting);
        else
            produced = dropped = waiting = 0;
    }
    bool readVram(uint8_t *dst, uint32_t sizeBytes)
    {
        return ps2x::pcsx2gs::wanted() && ps2x::pcsx2gs::readVram(dst, sizeBytes);
    }
    bool readLocalToHost(uint8_t *dst, uint32_t byteCount, uint64_t bitbltbuf, uint64_t trxpos, uint64_t trxreg)
    {
        return ps2x::pcsx2gs::wanted() && ps2x::pcsx2gs::readLocalToHost(dst, byteCount, bitbltbuf, trxpos, trxreg);
    }
    void resetGs()
    {
        if (ps2x::pcsx2gs::wanted())
            ps2x::pcsx2gs::resetGs();
    }
    void shutdown()
    {
        if (ps2x::pcsx2gs::wanted())
            ps2x::pcsx2gs::shutdown();
    }
}
