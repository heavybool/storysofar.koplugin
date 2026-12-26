-- Optional: your own background for books you read before using this plugin.
-- It appears only in books numbered higher than `through`. The example below
-- is made up; replace it, or leave it alone, since it matches no real series.
-- Entry: { "Name", "What to remember", { "Other name", "Nickname" } }
return {
["Example Lighthouse Saga"] = { through = 2,
Characters = {
{ "Mara Venn", [[Keeper of the north light. Lost her boat in book 1 and found the map in book 2.]], { "Mara", "The Keeper" } },
},
Places = {
{ "North Light", "The lighthouse where the story begins." },
},
Terms = {
{ "Salt Oath", "A promise that cannot be broken at sea." },
},
},
}
