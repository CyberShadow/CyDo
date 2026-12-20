Large instances show the opened task and sidebar sooner

The first catalog packet includes the sidebar roots and the opened task, its ancestors, and its direct children. The smaller catalog omits default field values. Settings and replay details arrive when you open a task. On a cold page load, the opened task's conversation appears sooner. The rest of the catalog arrives in later packets while you can already see the first rows. A server-side catalog store prepares task rows once and reuses them for each connection. Changes to a row can arrive on their own when its details stay the same.
