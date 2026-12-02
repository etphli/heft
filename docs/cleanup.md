# Reviewing a cleanup

**Preview** lists the proposed paths and estimated allocation. A suggestion that takes hours to rebuild requires a second confirmation. Read **Explain** for the matching rule, rebuild instructions and Git or open-file evidence. A recent project, a tracked file or a failed safety check can lock an item. Unknown Git status stays locked until Heft can verify it in a new recommendation.

**Move to Trash** asks the engine to check the original recommendation again at action time. Changes to the rule, file identity, contents, Git state or open files can invalidate the selection. Each item gets its own result. A moved item stays on disk and remains recoverable through **History** while it is present in Trash.

**Undo** uses the ledger to identify the moved item and its original destination. If that name is occupied, use **Restore Alongside** to retain both items. If the Trash entry has been replaced or removed outside Heft, a restore can fail. The error identifies the affected item.

In **History**, **Empty Trash…** opens a confirmation for the selected items that Heft moved and verified. **Empty Selected Items** removes those items permanently. Heft compares free space on the affected volume before and after the operation when it can obtain comparable readings. Other writes, APFS clones and filesystem snapshots can change that delta. A cross-volume batch may have no single meaningful delta.

Volume samples, folder snapshots and the cleanup ledger are stored locally in the user's Application Support directory. Manage scan roots and notifications in the app.

The read-only `heft-cli recommend` and `heft-cli explain` commands load the built-in rules and user rule files from `~/Library/Application Support/Heft/rules.d`. Ignored paths and disabled rules set in the app apply only there.
