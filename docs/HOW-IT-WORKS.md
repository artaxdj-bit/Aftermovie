# How Aftermovie works

A short guide for people who want to read or change the code. The app turns photos and videos from a trip or a party into an aftermovie: a short video cut to music. It is one macOS app, written in Swift 6 with SwiftUI. Everything it does with your photos, videos and requests happens on the Mac.

The main idea: **Gemma decides what goes into the aftermovie. Swift decides how it is cut and how long each shot lasts.** Gemma never sees the pictures and never writes timings. It reads short text descriptions and answers with a list of shots, scenes and a style.

## The parts

All app code is in `MyApp/`.

| Folder | What it does |
|---|---|
| `Interface` | The window: screens, chat, player, colors |
| `Application` | Projects, import, saving, model download, and the order in which everything runs |
| `MediaAnalysis` | Looks at photos and videos and describes them |
| `Music` | Analyzes the tracks: beats, loudness, structure |
| `Montage/Director` | Talks to Gemma |
| `Montage/Engine`, `Montage/Timing` | Turn Gemma's answer into an exact plan of the aftermovie |
| `Rendering` | Draws the frames and writes the MP4 |
| `Domain`, `Montage/Domain` | The data types the parts share |
| `Diagnostics` | Records of each run, for developers |

The screens never talk to the models or the engine themselves. They go through one class:

```
screens (Interface/*View)  →  MovieStore  →  ProjectAnalysisModel  →  analysis, Gemma, engine, renderer
```

`ProjectAnalysisModel` holds the open project and decides what runs after what. The work itself is in the files next to it: `MediaImport` (files on their way into a project), `MediaAnalysisRun` (the analysis), `MontageRevisionWorkflow` (making, saving and rendering an aftermovie), `ProjectFolders` (where projects are kept).

Apart from `Interface` and the entry point `MyApp.swift`, no code uses SwiftUI or AppKit.

## From photos to an aftermovie

**1. Import.** Your files stay where they are. The project keeps only links to them. The exception is photos dragged from Apple Photos: they arrive as copies, and the project keeps those copies.

**2. Analysis.** It starts by itself after import. Apple Vision finds people and faces, FastVLM writes a short caption, MobileCLIP recognizes the scene and the type of shot, D-FINE finds objects, and Depth Anything estimates depth. Videos are sampled along their length and split into events, so that a good moment can be used without the rest. The results are saved, so new requests don't repeat the work.

**3. The index.** Swift turns the results into a plain text list with a few lines for each photo and video. This list is all Gemma knows about your files.

**4. Gemma.** There are two calls, and sometimes a third:

- *Concept:* the style, the tempo, the music track, and the length if your request names one.
- *Creative direction:* which photos and videos to use, in what order and in which scenes, and which are the key shots.
- *More materials:* only if the aftermovie would come out more than 20% shorter than you asked. It is made once at most.

Swift also reads the length from your request, and its reading comes first. If you choose a style yourself, Gemma is told which one. The prompts are in Russian: they were written and tested that way, and Gemma's answers change with any change of the text.

**5. The plan.** The engine works out the length of every shot, places the cuts to the music, picks the part of each video, frames the photos and chooses between a cut and a dissolve. The result is a complete plan, which is checked before rendering.

**6. Rendering.** The renderer follows the plan and writes an MP4: H.264, 1280×720, 30 fps, SDR. HDR video is converted. The sound is the music track; the original sound of the videos is not used.

Every aftermovie is saved as a new version with its plan, and earlier versions are not overwritten. **Remove shot** doesn't ask Gemma: Swift takes the shot out of the plan, fits the rest to the music and renders again.

## Where to change things

**The look of the app.** Colors, sizes, fonts and animation times are in `Interface/Theme.swift`. Each screen has its own file next to it.

**A style.** Styles are data, not code. All five are in `Montage/Engine/MontageTemplate.swift`: shot lengths, rhythm, camera moves, transitions and color. The engine and the renderer read these values and never check the name of the style. To add a style:

1. Describe it in `MontageTemplate.swift` and add it to `all`. Its `summary` is the line Gemma reads when it picks a style.
2. Add its card to the list in `Interface/MovieItems.swift`.
3. Add its small preview in `Interface/StylePreview.swift`.

**What Gemma is asked.** The prompts are in `Montage/Director/CreativeDirectorPrompts.swift`, and the answer is read in `Montage/Engine/MontageDirectionParser.swift`. Change them together.

**A model.** The three downloaded models are described in one file, `Application/DownloadedModel.swift`: name, license, address, version, checksums, and how the app recognizes the folder. The app asks for a role, not for a name: `director` comes up with the aftermovie, `captions` describes the photos, `scenes` tells the scenes apart. To try another model, change its entry there.

- The director is loaded with MLX Swift in `Montage/Director/GemmaDirectorRuntime.swift`. The prompts were written for Gemma 4 12B, so check them with the new model.
- `captions` and `scenes` are tied to their file formats: the code that runs them is in `MediaAnalysis/FastVLM/` and `MediaAnalysis/MobileCLIPS2/`. A new version of the same model needs only the new entry; a different model needs new code there.
- D-FINE and Depth Anything come inside the app, in `Resources/`.

After changing a model, make a few aftermovies and compare them. Different captions or a different Gemma give different aftermovies, even with the same code.

## Network

`Application/ModelDownload.swift` is the only file that makes network requests. It downloads the models from Hugging Face and checks every file. Links, such as those to the licenses, open in your browser.
