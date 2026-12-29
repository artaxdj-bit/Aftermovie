# Questions and problems

Aftermovie turns your photos and videos into a short aftermovie: the best moments of a trip, a party or a holiday, cut to music.

## Installing

### macOS says it can't open Aftermovie

Aftermovie is not notarized by Apple, so macOS blocks it the first time.

1. Try to open Aftermovie once and close the warning.
2. Open **System Settings → Privacy & Security** and scroll down to **Security**.
3. Click **Open Anyway** and enter your Mac password.

You only do this once. [Apple's instructions](https://support.apple.com/guide/mac-help/open-a-mac-app-from-an-unidentified-developer-mh40616/mac).

### There is no Open Anyway button

It stays there for about an hour after you try to open the app. Open Aftermovie again, then go back to Privacy & Security. On a Mac managed by a company or a school, this may be turned off by the administrator.

### Why is it not notarized?

Notarization needs a paid Apple Developer membership, and Aftermovie is a free project. macOS is right to warn you: Apple has not checked this app. The code is in this repository, so you can read what it does. Download Aftermovie only from the Releases page here.

### macOS says the app is damaged

Delete it, download the DMG again from the Releases page and drag the app to Applications once more. If you see the same message, please open an issue.

## Your Mac

### Which Mac do I need?

Apple silicon, 24 GB of memory and macOS 27. To see what you have, open the Apple menu → **About This Mac**.

### Will it work with 16 GB of memory?

Not yet. Gemma, the model that plans the movie, took about 17 GB in my tests. A version for 16 GB is coming.

### Does it work on Intel Macs, Windows or iPhone?

No, only on Macs with Apple silicon.

## Models

### Why does it download 13.8 GB?

These are the models that look at your photos and plan the movie. They run on your Mac instead of a server, so they have to be on your disk. Keep about 16 GB free.

### The download stopped

You can pause, quit or lose the connection: Aftermovie continues from where it stopped. If it says there is not enough space, free some up and try again. If it doesn't move for a long time, quit the app and open it again. The models come from Hugging Face, so check that your network doesn't block it.

### Does it need the internet after that?

No. Your photos, videos and requests stay on your Mac.

## Making an aftermovie

### Can I drag photos straight from Apple Photos?

Yes. Select them in Photos and drop them on the Aftermovie window. Photos hands over copies, so Aftermovie keeps them inside the project; when you delete the project, they go with it. Your Photos library is not changed.

If some photos are only in iCloud, or something doesn't arrive, export them first: choose **File → Export** in Photos, save them to a folder and drop that folder into Aftermovie. If your files are in iCloud Drive, download them to your Mac first.

### How long does it take?

A couple of minutes for a small folder. On my MacBook Pro with M4 Pro and 24 GB of memory, 46 files (36 photos and 10 videos) took 53 seconds to look through, and a 48-second movie took 45 seconds more. More files and longer videos take longer. A second movie from the same files skips the first part.

### The movie is shorter than I asked

Usually there were not enough good shots for that length. Add more photos and videos, or ask for a shorter movie.

### It didn't use my video, or a photo I like

Aftermovie chooses the shots itself and may skip some. Say in your request what you want to see, or make a movie from a smaller folder. There is no way to lock a shot yet.

### Can I change a finished movie?

You can remove a shot. For anything else, write a new request and Aftermovie makes a new movie. Editing with words is coming.

### Can I keep the sound of my videos?

No, the movie has only music.

### Can I get a movie in higher quality than 720p, or in HDR?

Not yet. Movies are 720p at 30 fps for now. You can add HDR videos, but the movie comes out in standard range. Higher quality and HDR are coming.

### Can I use my own music?

Yes, any track you like. There are also eleven built-in tracks, and Aftermovie can choose one for you. If you plan to post the movie, check that you have the right to use the track.

## Licenses

### Is it open source?

It is source available: MIT with the Commons Clause. You can read, change and share the code, but you can't sell it.

### Who owns the movies?

You do. The models have their own terms: Apple allows FastVLM and MobileCLIP only for non-commercial scientific research and academic development. Read them in **Aftermovie → Licenses**.

## Something else

Open an issue and tell me your Mac model, its memory, your macOS version, what you did and what you saw. A screenshot helps. Please don't post private photos.
