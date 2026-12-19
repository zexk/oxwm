const std = @import("std");
const testing = std.testing;
const lua = @import("lua");
const Config = lua.config_mod.Config;

test "test-config.lua loads without errors" {
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();

    const initialized = lua.init(&cfg);
    if (!initialized) {
        return error.LuaInitFailed;
    }
    defer lua.deinit();

    const loaded = lua.loadFile("resources/test-config.lua");
    try testing.expect(loaded);
}

test "spawn argv table keeps every argument" {
    var cfg = Config.init(testing.allocator);
    defer cfg.deinit();
    try testing.expect(lua.init(&cfg));
    defer lua.deinit();

    try testing.expect(lua.loadFile("resources/test-spawn.lua"));

    const kb = cfg.keybinds.items;
    try testing.expectEqualStrings("'xtalia' 'grab'", kb[kb.len - 3].str_arg.?);
    try testing.expectEqualStrings("'echo' 'it'\\''s'", kb[kb.len - 2].str_arg.?);
    try testing.expectEqualStrings("a | b", kb[kb.len - 1].str_arg.?);
}
