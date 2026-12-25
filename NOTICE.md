# Notice

Murmur is a modified version of VoiceInk.

- Original work: VoiceInk, Copyright © Prakash Joshi Pax, https://github.com/Beingpax/VoiceInk, commit `5cf884da2467dd440cde9b4239563ffac5351761`
- Modifications: Copyright © 2026 Joye Huang
- Licence of the combined work: GNU General Public License v3.0, see [LICENSE](LICENSE)

The first commit of this repository is the unmodified VoiceInk source, so `git log` and `git diff` show every change.

## Main changes, December 2026

- Added murmurs, the local server in `server/`, inline editing, vocabulary learned from edits, and speaker echo cancellation.
- Changed the name, icon and parts of the interface.
- Removed in-app updates, announcements, licensing and trial, iCloud dictionary sync, and links to VoiceInk's website and support.

## VoiceInk names that remain

- "VoiceInk Refine" is an on-device model published by VoiceInk's author. Murmur downloads it from Hugging Face (`beingpax/VoiceInk-Refine-*`) only if you select it, under the terms given there.
- Dictionary files exported from VoiceInk can be imported.

## Bundled code

| Component | Licence |
| --- | --- |
| SpeexDSP (`Murmur/Infrastructure/Audio/EchoCancellation/SpeexDSP`), modified | BSD-3-Clause, see `LICENSE-SpeexDSP.txt` there |
| Silero VAD v5.1.2 model (`Murmur/Resources/models`) | MIT |

## Dependencies fetched at build time

| Component | Licence |
| --- | --- |
| whisper.cpp, LLMkit, Transcribe-cpp-swift, mlx-swift, mlx-swift-lm, swift-markdown-ui, NetworkImage, kubai-icons-swift, ZIPFoundation, EventSource, yyjson | MIT |
| mediaremote-adapter | BSD-3-Clause |
| swift-cmark | BSD-2-Clause and others |
| FluidAudio, swift-transformers, swift-huggingface, swift-jinja, swift-syntax, swift-asn1, swift-atomics, swift-collections, swift-crypto, swift-numerics | Apache-2.0 |

Speech and language models are downloaded at run time and have their own licences. The server's Python packages are listed in `server/requirements.txt`.

Provider names and logos are trademarks of their owners. They only identify the services Murmur can connect to.
