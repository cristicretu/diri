#!/usr/bin/env python3
# One made-up working day: the projects and chats every picture and clip of the app shows.
# day.py <home> <scene>   writes <home>/.diri-odin/state.json. scenes.odin puts 'bundle' and 'feed' in Closed.
import json, os, sys, time
home, scene = sys.argv[1], sys.argv[2]
now = int(time.time())
OPUS, SOL, NEON, SONNET = 'claude-opus-5-5', 'gpt-6.2-sol', 'gemini-4-neon-high', 'claude-sonnet-5-5'
GROUPS = ['storefront', 'tidepool', 'field-notes']
provider = lambda m: {'c': 'claude', 'g': 'codex' if m.startswith('gpt') else 'gemini'}[m[0]]

def chat(id, group, title, mins, *turns, model=OPUS, **more):
    messages, t = [], now - mins * 60 - 200 * len(turns)
    for asked, said, secs, *steps in turns:
        messages.append(dict(from_user=True, model_id='', text=asked, steps=[], started_at=t))
        messages.append(dict(from_user=False, model_id=model, text=said, steps=[s for s, _ in steps], step_meta=[m for _, m in steps], started_at=t + 3, worked_secs=secs))
        t += 190
    return dict(dict(id=id, kind='chat', group_idx=GROUPS.index(group), title=title, named=True, cwd=f'{home}/{group}', model_id=model, last_provider=provider(model), running=False, pinned=False, archived=False, perm_mode='auto', updated_at=now - mins * 60, messages=messages), **more)

RECEIPTS = '''It's the retry, not the webhook. When the mail provider takes longer than ten seconds we give up and send again, but the first one has already gone out.

There are three ways to stop it:

1. Give each receipt a key, so a second try is the same message
2. Wait thirty seconds instead of ten
3. Ask the provider whether it was sent before trying again

I would take the first:

```ts
await mail.send(receipt, {
  idempotencyKey: `receipt-${order.id}`,
})
```

Nothing is changed yet.'''

T = [
    chat('export', 'storefront', 'Speed up the order export', 1, ('Where do we build the CSV for the order export?', 'In `src/export.ts`. It asks `batch.ts` for 500 orders at a time and writes each batch to the file.', 14, ('Search exportRows in src', 's:d'), ('Read src/export.ts', 'r:d'))),
    chat('receipts', 'storefront', 'Customers get two receipts', 6, ('Some customers get the same receipt twice. Find out why.', RECEIPTS, 212, ('Read src/receipts.ts', 'r:d'), ('Read src/mail.ts', 'r:d'), ('Search webhook in src', 's:d'))),
    chat('address', 'storefront', 'Add address book to checkout', 14, ('Let people save more than one address and pick one at checkout.', 'People can now save several addresses and pick one at checkout.\n\nThe last one they used comes first. Deleting an address never changes a past order.\n\nAll 31 tests pass.', 173, ('Read src/address.ts', 'r:d'), ('Edited src/address.ts', 'e+38-4:d'), ('Run the checkout tests', 'c:d'))),
    chat('cent', 'storefront', 'Cart total is off by a cent', 52, ('The cart and the invoice are a cent apart. Why?', 'The cart rounds tax once and the invoice rounds it on every line. I moved the rounding into `taxForLine`, so now they agree.', 88, ('Read src/tax.ts', 'r:d'), ('Edited src/tax.ts', 'e+6-9:d')), model=SOL),
    chat('api', 'tidepool', 'Move the app to the new API', 4, ('Move the whole app to version 3 of the API. Split it up however you like.', '', 0)),
    chat('sleep', 'tidepool', 'Sync stops after sleep', 33, ('Sync never starts again when the Mac wakes up.', "The queue waited for a timer that doesn't run while the Mac sleeps. It now starts again as soon as the network is back.\n\nI put the Mac to sleep in the middle of an upload to check, and the upload finished.", 249, ('Read src/queue.ts', 'r:d'), ('Edited src/queue.ts', 'e+21-8:d')), model=NEON),
    chat('dark', 'field-notes', 'Dark mode for the reading view', 21, ('Add a dark theme to the reading view.', 'Text, links and code blocks follow the system now. Only photos that glare are dimmed, the rest look the same in both themes.\n\nI compared twelve pages in light and dark. Nothing else changed.', 205, ('Read src/theme.css', 'r:d'), ('Edited src/theme.css', 'e+44-3:d')), model=SOL),
    chat('photos', 'field-notes', 'Photos load slowly on the trip page', 70, ('The trip page takes six seconds to show its photos.', 'Every photo was sent at full size. The page now asks for the width it shows, and the ones below the fold wait until you scroll.', 131, ('Read src/trip.ts', 'r:d'))),
    chat('bundle', 'field-notes', 'Trim the bundle', 1500, ('Make the first load smaller.', 'The map was loaded on every page. Now it loads only on the two pages that show one.', 160)),
    chat('feed', 'field-notes', 'RSS feed drops images', 2900, ('Images are missing from the feed.', 'The feed used paths that only work on the site itself. They are full addresses now.', 65), model=NEON),
]
if scene != 'family':
    T[4]['messages'][1].update(text='Search, sync, settings and import are on version 3. The old client is gone, and all 118 tests pass.', worked_secs=1460)
else:
    api = T[4]
    api.update(running=True, updated_at=now)
    api['messages'][1].update(text="I'll check them against each other when they're back.", started_at=now - 190, worked_secs=70)
    born = now - 190 + 30
    kids = [('search', 'Search', OPUS, 'Search asks the new endpoint now. Filters kept their names, so nothing changes for people.', 'Run the search tests'),
            ('sync', 'Sync', SOL, "The queue already waits when the API says slow down. I'm running its tests against the new one.", 'Run the sync tests'),
            ('settings', 'Settings', OPUS, 'Two settings have new names in version 3. I can read both for a while, so nobody loses theirs.', 'Read src/settings.ts'),
            ('import', 'Import', NEON, 'The old export files still open. I found two fields that moved and mapped them.', 'Read src/import.ts')]
    for key, title, model, said, step in kids:
        k = chat(f't-{born}-{key}', 'tidepool', title, 0, (f'Move {title.lower()} to version 3 of the API. Keep the tests passing.', said, 0, (step, 'r:r' if step.startswith('Read') else 'c:r')), model=model)
        k['messages'][0]['mention'] = dict(direct=True, parent_thread_id='api')
        k.update(parent_id='api', task_by='api', turn_by='api', running=True, updated_at=now)
        if key == 'settings':
            k['pending_ask'] = dict(id='q-settings', provider='claude', tool_use_id='tu', msg_idx=1, questions=[dict(question='Keep reading the old names for a while?', header='', multiSelect=False, options=[dict(label='Yes, for one release'), dict(label='No, rename them once')])])
        T.append(k)

if scene == 'window':  # the export is fixed, and what changed is in a real repository beside the chat
    import subprocess
    repo = f'{home}/storefront'
    EXPORT = ["""import { batches, batchOf } from './batch'
import { csv } from './csv'
import type { File, Options, Row } from './types'

export async function exportRows(rows: Row[], opts: Options, file: File) {
  for (const at of batches(rows)) {
    await file.write(csv(await batchOf(rows, at, opts)))
  }
  await file.close()
}
""", """import { batches, SIZE } from './batch'
import { csv } from './csv'
import { sortRows } from './sort'
import type { File, Options, Row } from './types'

export async function exportRows(rows: Row[], opts: Options, file: File) {
  const sorted = sortRows(rows, opts.by)
  for (const at of batches(sorted)) {
    await file.write(csv(sorted.slice(at, at + SIZE)))
  }
  await file.close()
}
"""]
    BATCH = ["""import { sortRows } from './sort'
import type { Options, Row } from './types'

export const SIZE = 500

export function* batches(rows: Row[]) {
  for (let at = 0; at < rows.length; at += SIZE) yield at
}

export async function batchOf(rows: Row[], at: number, opts: Options) {
  const sorted = sortRows(rows, opts.by)
  return sorted.slice(at, at + SIZE)
}
""", """import type { Row } from './types'

export const SIZE = 500

export function* batches(rows: Row[]) {
  for (let at = 0; at < rows.length; at += SIZE) yield at
}
"""]
    TEST = ["""import { expect, test } from 'vitest'
import { exportRows } from '../src/export'
import { memoryFile, orders } from './helpers'

test('keeps the order people chose', async () => {
  const file = memoryFile()
  await exportRows(orders(20), { by: 'date' }, file)
  expect(file.lines()[1]).toContain('2026-11-02')
})
"""]
    TEST.append(TEST[0] + """
test('exports 50,000 rows in time', async () => {
  const file = memoryFile()
  await exportRows(orders(50_000), { by: 'date' }, file)
  expect(file.lines()).toHaveLength(50_001)
}, 10_000)
""")
    git = lambda *a: subprocess.run(['git', '-C', repo, '-c', 'user.name=Ada', '-c', 'user.email=ada@example.com', *a], check=True, capture_output=True)
    for turn in (0, 1):
        for name, text in (('src/export.ts', EXPORT), ('src/batch.ts', BATCH), ('test/export.test.ts', TEST)):
            os.makedirs(os.path.dirname(f'{repo}/{name}'), exist_ok=True)
            open(f'{repo}/{name}', 'w').write(text[turn])
        if turn == 0: git('init', '-q', '-b', 'faster-export'); git('add', '-A'); git('commit', '-q', '-m', 'Export orders')
    T[0] = chat('export', 'storefront', 'Speed up the order export', 1,
        ('The order export times out over 10,000 rows. Find out why and fix it.', 'The export no longer times out: 50,000 rows take 6.1 seconds.\n\nEvery batch sorted all the rows again. Now `exportRows` sorts them once and each batch takes its slice.\n\nAll 42 tests pass.', 102, ('Read src/export.ts', 'r:d'), ('Read src/batch.ts', 'r:d'), ('Edited src/export.ts', 'e+5-3:d'), ('Run the export tests', 'c:d')),
        ('Add a test for the large case too', 'Added one with 50,000 rows to `export.test.ts`. It fails on the old code and passes on the new one.', 37, ('Edited test/export.test.ts', 'e+6-0:d'), ('Run the export tests', 'c:d')))

prefs = dict(onboarding_completed=True, dark_mode=True, ui_zoom=1.0, sidebar_width=244.0, alerts_on=False, sounds_on=False, default_model=OPUS)
os.makedirs(f'{home}/.diri-odin', exist_ok=True)
json.dump(dict(version=1, prefs=prefs, groups=[dict(name=g, path=f'{home}/{g}') for g in GROUPS], threads=T), open(f'{home}/.diri-odin/state.json', 'w'), ensure_ascii=False)
