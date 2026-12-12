// LOCAL PATCH (macOS Metal): restore ps2_recomp CLI entry point when src/runner is not present.
#include "ps2recomp/ps2_recompiler.h"

#include <cstdio>
#include <exception>
#include <string>

int main(int argc, char **argv)
{
    if (argc < 2)
    {
        std::fprintf(stderr, "Usage: %s <config.toml>\n", argv[0]);
        return 1;
    }

    try
    {
        ps2recomp::PS2Recompiler recompiler(argv[1]);
        if (!recompiler.initialize())
        {
            std::fprintf(stderr, "ps2_recomp: failed to initialize from %s\n", argv[1]);
            return 1;
        }
        if (!recompiler.recompile())
        {
            std::fprintf(stderr, "ps2_recomp: recompilation failed\n");
            return 1;
        }
        recompiler.generateOutput();
        recompiler.printReport();
        return 0;
    }
    catch (const std::exception &e)
    {
        std::fprintf(stderr, "ps2_recomp: exception: %s\n", e.what());
        return 1;
    }
}
