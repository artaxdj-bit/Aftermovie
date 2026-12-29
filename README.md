<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" width="360" alt="Aftermovie">
  </picture>
</h1>

<p align="center">
  <a href="https://github.com/artaxdj-bit/Aftermovie/releases/latest/download/Aftermovie.dmg"><img src="docs/download.png" width="300" alt="Download for Mac"></a>
  <br>
  <sub>Version 0.9, free. Needs macOS 27, Apple silicon and 24 GB of memory.<br>The first time, macOS asks you to allow it: <a href="#install">how to open it</a>.</sub>
</p>

**Turn photos and videos from your party, vacation or concert into a short aftermovie.**

An aftermovie is a short video of the best moments, cut to music. Drop in your files, say what you want in your own words, and the app picks the shots and puts them together. Music is built in, or use any track of your own. Everything runs on your Mac.

I had ideas I couldn't build on my own, and that always bothered me. With the help of AI, Claude and ChatGPT, I can finally make them real. For years I have used things people built and shared here for free. This is my way of giving something back.

![The start screen of Aftermovie: drop your photos and videos](docs/start.webp)

## What you need

- A Mac with Apple silicon and 24 GB of memory
- macOS 27
- About 16 GB of free disk space for the models
- Internet for the first launch only

## Install

1. [Download Aftermovie.dmg](https://github.com/artaxdj-bit/Aftermovie/releases/latest/download/Aftermovie.dmg), open it and drag Aftermovie to your Applications folder.
2. Open Aftermovie from Applications. macOS will block it the first time, because the app is not notarized by Apple.
3. Open **System Settings → Privacy & Security**, scroll down to **Security** and click **Open Anyway**. The button stays there for about an hour after you try to open the app.
4. Confirm that you want to open it and enter your Mac password.

You only do this once. More answers are in [Questions and problems](docs/FAQ.md). Apple explains it [here](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac).

On the first launch Aftermovie downloads its models, 13.8 GB in total. You can pause, or quit and come back later: it continues where it stopped. After that it works offline.

## Make your aftermovie

![A folder of holiday photos and videos in Aftermovie](docs/library.webp)

1. **Drop in a folder** with your photos and videos, up to 500 files.
2. **Say what you want.** You can write while it is still looking through your files:
   - *Our holiday, upbeat, 15 seconds*
   - *Slow and romantic, 30 seconds*
   - *A birthday party, 20 seconds*
3. **Watch it.** Don't like a shot? Remove it. Want a different aftermovie? Write a new request, and the app makes another.
4. **Save or share it.** You get an MP4, 720p at 30 fps.

![The app with a finished aftermovie: the player, the timeline and the chat](docs/movie.webp)

It takes a couple of minutes. On my MacBook Pro with M4 Pro and 24 GB of memory, Aftermovie looked through 46 files (36 photos and 10 videos) in 53 seconds and made a 48-second aftermovie in 45 seconds more.

Your original files are never changed. If the aftermovie comes out shorter than you asked, the app tells you.

## Styles

Aftermovie picks a style from your words, or you can choose one yourself.

| Style | What it feels like |
|---|---|
| **Story** | The story of your trip, with several photos on screen |
| **Romance** | Slow and warm, shots melt into each other |
| **Cinema** | A calm pace, like a film |
| **Drive** | Fast cuts on the beat |
| **Celebration** | A flash, and the moment freezes |

## Music

The app picks a track and cuts the aftermovie to it. Eleven tracks are built in, and you can use your own.

All built-in tracks are [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/) (public domain). Thank you to the people who made them:

| Track | Artist |
|---|---|
| [50 Over The Speed Limit](https://freemusicarchive.org/music/holiznacc0/power-pop/50-over-the-speed-limit/) | HoliznaCC0 |
| [Feather In A Storm](https://freemusicarchive.org/music/John_Bartmann/softly-boldly-with-a-piano/feather-in-a-storm/) | John Bartmann |
| [Flying](https://freemusicarchive.org/music/holiznacc0/retro-gamer-soundtrack/flying-1/) | HoliznaCC0 |
| [Happy Dance](https://freemusicarchive.org/music/holiznacc0/power-pop/happy-dance-2/) | HoliznaCC0 |
| [Love](https://freemusicarchive.org/music/holiznacc0/only-in-the-milky-way-part-1/love-1/) | HoliznaCC0 |
| [Love Love Love](https://freemusicarchive.org/music/holiznacc0/power-pop/love-love-love/) | HoliznaCC0 |
| [Mutant Club](https://freemusicarchive.org/music/holiznacc0/power-pop/mutant-club/) | HoliznaCC0 |
| [Snow Drift](https://freemusicarchive.org/music/holiznacc0/winter-lofi/snow-drift/) | HoliznaCC0 |
| [Ukraine](https://freemusicarchive.org/music/holiznacc0/scores/ukraine/) | HoliznaCC0 |
| [Washed Up](https://freemusicarchive.org/music/holiznacc0/ocean-memory-lo-fi-chill/washed-up/) | HoliznaCC0 |
| [Winter Blues](https://freemusicarchive.org/music/holiznacc0/winter-lofi/winter-blues/) | HoliznaCC0 |

## How it works

Small models look at every photo and video and describe what is in them. Gemma reads those descriptions and your request, then decides what goes into the aftermovie and in what order. Aftermovie does the editing: it sets the length of each shot, places the cuts to the music, and renders the video.

All of it happens on your Mac. Your photos and videos are not uploaded anywhere.

If you want to read the code, start with [How Aftermovie works](docs/HOW-IT-WORKS.md).

## Coming soon

- Edit a finished aftermovie with words
- Mix styles
- Export in higher resolution than 720p, and in HDR
- A version for Macs with 16 GB of memory

## Thank you

Aftermovie stands on the work of these teams:

| Project | What it does here | License |
|---|---|---|
| [Gemma 4 12B](https://huggingface.co/google/gemma-4-12B-it) | Comes up with the aftermovie | [Apache 2.0](https://ai.google.dev/gemma/docs/gemma_4_license) |
| [FastVLM 0.5B](https://github.com/apple/ml-fastvlm) | Describes your photos and videos | [Apple ML Research Model License](https://github.com/apple/ml-fastvlm/blob/main/LICENSE_MODEL) |
| [MobileCLIP-S2](https://github.com/apple/ml-mobileclip) | Recognizes scenes and types of shots | [Apple ML Research Model License](https://github.com/apple/ml-mobileclip/blob/main/LICENSE_MODELS) |
| [Depth Anything V2 Small](https://github.com/DepthAnything/Depth-Anything-V2) | Estimates depth | [Apache 2.0](https://github.com/DepthAnything/Depth-Anything-V2/blob/main/LICENSE) |
| [D-FINE](https://github.com/Peterande/D-FINE) | Finds objects | [Apache 2.0](https://github.com/Peterande/D-FINE/blob/master/LICENSE) |
| [MLX Swift](https://github.com/ml-explore/mlx-swift) and [MLX Swift LM](https://github.com/ml-explore/mlx-swift-lm) | Run Gemma on your Mac | [MIT](https://github.com/ml-explore/mlx-swift/blob/main/LICENSE) |
| [swift-transformers](https://github.com/huggingface/swift-transformers) | Prepares text for the models | [Apache 2.0](https://github.com/huggingface/swift-transformers/blob/main/LICENSE) |

The photos in the screenshots are by people who shared them under [CC BY 2.0](https://creativecommons.org/licenses/by/2.0/): [photo credits](docs/CREDITS.md).

**FastVLM and MobileCLIP:** Apple allows these models to be used only for non-commercial scientific research and academic development. Commercial use, product development, and use in any commercial product or service are not allowed. They are not included in this repository or in the DMG: the app downloads them on first launch, and you are responsible for following their licenses. Aftermovie uses a modified community version of FastVLM: [fastvlm-0.5b-captions](https://huggingface.co/riddhimanrana/fastvlm-0.5b-captions).

The license texts are also in the app: **Aftermovie → Licenses**.

## License

Copyright (c) 2026 artaxdj

Idea, algorithms, architecture and design by artaxdj. Code written with AI (Claude and ChatGPT).

Aftermovie is free, and its source is available under the [MIT License with the Commons Clause](LICENSE):

- You can use, change and share the code.
- You can't sell it, or sell a product or service whose value comes mostly from it.
- Keep the copyright and license notice, with the author's name, in every copy.

The aftermovies you make are yours. Use them any way you like.

This license covers the code of Aftermovie. The models, the music and the photos have their own licenses, listed above.
