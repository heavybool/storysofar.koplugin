# Story So Far for KOReader

> **Vibecoded with AI.** I built this with Claude. It's just a cool idea I wanted to share.

Put a book down for two weeks and forgotten who everyone is? This KOReader plugin writes a recap and an X-Ray (characters, places, terms) from the part of the book you have actually read. When you start the next book in a series, it brings its notes on the earlier ones along.

## What it does

- **Recap:** the story up to your page, in about 350 words.
- **X-Ray:** characters, places and terms. Hold a name on the page to look it up from the dictionary window.
- **Chapter notes:** a short note on each chapter, kept as you go.
- **Ask a question:** answered from your notes and the text you have read.
- **Series memory:** in book 3, a character's entry shows this book first, then what your notes said in books 2 and 1. Notes from later books are never shown in an earlier one.

## About spoilers

The plugin sends only text up to your current page, and tells the model not to use outside knowledge. A model can still slip, so treat this as a strong precaution and not a guarantee.

## What leaves your device

When you confirm an update, the new text you have read since the last one is sent to the provider you chose: Google (Gemini) or DeepSeek. Asking a question sends your question, your notes and recent text. Nothing is sent until you start one of these. Check your provider's terms on how it handles that text.

Notes are stored on your device.

## Install

1. Download `storysofar.koplugin.zip` from the Releases page and unzip it.
2. Get an API key from [Google AI Studio](https://aistudio.google.com/) or [DeepSeek](https://platform.deepseek.com/).
3. Open `storysofar.koplugin/keys.lua` in a text editor and paste the key between the quotes.
4. Copy the whole `storysofar.koplugin` folder into KOReader's `plugins` folder. On a Kobo that is `.adds/koreader/plugins/`.
5. Restart KOReader.

Never share your `keys.lua` once it has a key in it.

## Use

Open a book, then **Tools > Story So Far**. The first time, it asks which series the book is in and fills in a guess. Correct it, or choose **Not a series**.

Before each update it shows a rough cost. As a guide, a novel of a million characters works out at about $0.70 with Gemini or $0.15 with DeepSeek, spread over the whole book. Prices change, so check your provider.

**Update once more on the last page of a book**, so the next one in the series gets the full story.

For books you read before installing this, you can write your own background in `series.lua`. There is an example inside.

## Tested on

One Kobo, KOReader v2026.07.2, with EPUBs and Gemini. Other devices, PDFs and DeepSeek have not been tested on real hardware. Scanned pages without text do not work. Reports are welcome in Issues; please include your device, KOReader version, and the `storysofar` lines from `crash.log`.

## Similar plugins

[Assistant](https://github.com/omer-faruq/assistant.koplugin), [KOAssistant](https://github.com/zeeyado/koassistant.koplugin) and [X-Ray](https://github.com/ultimatejimmy/koreader-xray-plugin) also offer AI X-Ray features, and the first two do much more besides. This one is small and built around reading a series.

## Credits and licence

Written with the help of Claude. Licensed under [AGPL-3.0](LICENSE), like KOReader. Not affiliated with KOReader, Google or DeepSeek.
