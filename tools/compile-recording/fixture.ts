// Test fixture: a recorder stream as the client writes it to SavedVariables.
// Every ID, name and coordinate here is made up; none is game data.

export const FIXTURE = `
WayfinderCharData = {
  ["recorder"] = {
    ["v"] = 1, ["cap"] = 30000, ["head"] = 1, ["count"] = 16, ["dropped"] = 0, ["seq"] = 16,
    ["events"] = {
      { ["n"] = 1, ["k"] = "rec_start", ["t"] = 0, ["lv"] = 5, ["m"] = 9001, ["x"] = 40, ["y"] = 50,
        ["wx"] = -100, ["wy"] = 200.1, ["wi"] = 1, ["xt"] = 0, ["cl"] = "WARRIOR", ["r"] = "Troll",
        ["f"] = "Horde", ["d"] = "2026-12-01 10:00:00", ["ep"] = 1796032800, ["id"] = "abc123",
        ["zn"] = "Test Zone", ["sz"] = "Test Camp" },
      { ["n"] = 2, ["k"] = "quest_accept", ["t"] = 10, ["lv"] = 5, ["m"] = 9001, ["wx"] = -110, ["wy"] = 210,
        ["wi"] = 1, ["xt"] = 0, ["q"] = 70001, ["tl"] = "Fixture -- Quest", ["c"] = 90001, ["nm"] = "Fixture Giver" },
      { ["n"] = 3, ["k"] = "p", ["t"] = 20, ["lv"] = 5, ["m"] = 9001, ["wx"] = -150, ["wy"] = 210, ["wi"] = 1 },
      { ["n"] = 4, ["k"] = "quest_progress", ["t"] = 30, ["lv"] = 5, ["m"] = 9001, ["wx"] = -200, ["wy"] = 250,
        ["wi"] = 1, ["xt"] = 300, ["q"] = 70001, ["o"] = 1, ["f"] = 1, ["r"] = 2 },
      { ["n"] = 5, ["k"] = "quest_progress", ["t"] = 40, ["lv"] = 5, ["m"] = 9001, ["wx"] = -210, ["wy"] = 260,
        ["wi"] = 1, ["xt"] = 600, ["q"] = 70001, ["o"] = 1, ["f"] = 2, ["r"] = 2 },
      { ["n"] = 6, ["k"] = "quest_complete_ready", ["t"] = 41, ["lv"] = 5, ["m"] = 9001, ["wx"] = -210,
        ["wy"] = 260, ["wi"] = 1, ["xt"] = 600, ["q"] = 70001 },
      { ["n"] = 7, ["k"] = "quest_turnin", ["t"] = 100, ["lv"] = 5, ["m"] = 9001, ["wx"] = -110, ["wy"] = 210,
        ["wi"] = 1, ["xt"] = 900, ["q"] = 70001, ["xp"] = 300, ["mo"] = 50, ["c"] = 90001, ["nm"] = "Fixture Giver",
        ["ro"] = { 80001, 80002 }, ["ch"] = 2, ["ci"] = 80002, ["tl"] = "Fixture -- Quest" },
      { ["n"] = 8, ["k"] = "level", ["t"] = 101, ["lv"] = 6, ["m"] = 9001, ["wx"] = -110, ["wy"] = 210,
        ["wi"] = 1, ["xt"] = 900, ["nl"] = 6 },
      { ["n"] = 9, ["k"] = "quest_accept", ["t"] = 110, ["lv"] = 6, ["m"] = 9001, ["xt"] = 900, ["q"] = 70002 },
      { ["n"] = 10, ["k"] = "flight", ["t"] = 200, ["lv"] = 6, ["m"] = 9002, ["wx"] = 3000, ["wy"] = 3000,
        ["wi"] = 1, ["xt"] = 900, ["fr"] = 501, ["to"] = 502, ["frn"] = "Fixture Field, Test Zone",
        ["ton"] = "Fixture Port, Other Zone", ["s"] = 80, ["sx"] = -105, ["sy"] = 205, ["si"] = 1, ["sm"] = 9001 },
      { ["n"] = 11, ["k"] = "zone", ["t"] = 201, ["lv"] = 6, ["m"] = 9002, ["wx"] = 3000, ["wy"] = 3000,
        ["wi"] = 1, ["xt"] = 900, ["zn"] = "Other Zone" },
      { ["n"] = 12, ["k"] = "death", ["t"] = 260, ["lv"] = 6, ["m"] = 9002, ["wx"] = 3030, ["wy"] = 3040,
        ["wi"] = 1, ["xt"] = 1100 },
      { ["n"] = 13, ["k"] = "mark", ["t"] = 270, ["lv"] = 6, ["m"] = 9002, ["xt"] = 1100, ["tx"] = "camp ]] here" },
      { ["n"] = 14, ["k"] = "hearth", ["t"] = 300, ["lv"] = 6, ["m"] = 9001, ["xt"] = 1200, ["to"] = "Test Inn" },
      { ["n"] = 15, ["k"] = "bind", ["t"] = 320, ["lv"] = 6, ["m"] = 9001, ["xt"] = 1200, ["to"] = "Test Inn" },
      { ["n"] = 16, ["k"] = "rec_stop", ["t"] = 400, ["lv"] = 6, ["m"] = 9001, ["xt"] = 1500, ["why"] = "player" },
    },
  },
}
`;
