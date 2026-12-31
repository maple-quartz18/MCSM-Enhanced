// The scene provider only follows the verified main module in an enabled profile.
#include "../dm.h"
#include <assert.h>

module_t *g_mod;
int g_nmod;

int main(int argc, char **argv) {
    const char *verified = "c030115577de4703e8bdcf85eccf440f";
    module_t modules[2] = {0};
    g_mod = modules;
    dm_game_t game;
    dm_game_default_fill(&game);
    game.mcsm_scene_motion = 1;
    game.mcsm_scene_motion_build = verified;
    dm_game_set_override(&game);

    assert(!dm_mcsm_scene_motion_enabled());
    g_nmod = 1;
    strcpy(modules[0].name, "main");
    assert(!dm_mcsm_scene_motion_enabled());
    strcpy(modules[0].build_id, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    assert(!dm_mcsm_scene_motion_enabled());
    strcpy(modules[0].build_id, verified);
    assert(dm_mcsm_scene_motion_enabled());
    game.mcsm_scene_motion = 0;
    assert(!dm_mcsm_scene_motion_enabled());
    game.mcsm_scene_motion = 1;
    game.mcsm_scene_motion_build = NULL;
    assert(!dm_mcsm_scene_motion_enabled());
    game.mcsm_scene_motion_build = "";
    assert(!dm_mcsm_scene_motion_enabled());
    if (argc == 3) {
        dm_game_set_override(NULL);
        assert(dm_game_load_file(argv[1]));
        assert(dm_mcsm_scene_motion_enabled());
        assert(dm_game_load_file(argv[2]));
        assert(!dm_mcsm_scene_motion_enabled());
    }
    puts("MCSM scene capability: verified build only");
    return 0;
}
