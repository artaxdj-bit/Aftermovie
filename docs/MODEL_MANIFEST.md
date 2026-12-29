# Models

Where every model in Aftermovie comes from, which version it is, and under which license.

## Downloaded on the first launch

The address, version, size and SHA-256 of every file are in `MyApp/Application/DownloadedModel.swift`.

| Model | Hugging Face repository | Revision | Size | License |
|---|---|---|---|---|
| Gemma 4 12B, 8-bit, MLX | [mlx-community/gemma-4-12B-it-8bit](https://huggingface.co/mlx-community/gemma-4-12B-it-8bit) | `200bb6db075e137a4deb08838865ac4ddb86292e` | 12.7 GB | Apache 2.0, as stated for the original [google/gemma-4-12B-it](https://huggingface.co/google/gemma-4-12B-it) ([text](https://ai.google.dev/gemma/docs/gemma_4_license)). The mlx-community repository itself names no license |
| FastVLM 0.5B for captions, 4-bit | [riddhimanrana/fastvlm-0.5b-captions](https://huggingface.co/riddhimanrana/fastvlm-0.5b-captions) | `cc7459a5401faff09f98df213a4b6a180da6af8c` | 0.9 GB | `apple-amlr`, [Apple Machine Learning Research Model](https://huggingface.co/apple/FastVLM-0.5B/blob/main/LICENSE): research only |
| MobileCLIP S2, Core ML (`mobileclip_s2_image`, `mobileclip_s2_text`) | [apple/coreml-mobileclip](https://huggingface.co/apple/coreml-mobileclip) | `3e0a7bfb9fe83da8a3efaa3fd8f7df24214bb947` | 0.2 GB | [Apple Machine Learning Research Model](https://github.com/apple/ml-mobileclip/blob/main/LICENSE_MODELS): research only |

**Why FastVLM is not from Apple's own repository.** Aftermovie was built with a version of `apple/FastVLM-0.5B` fine-tuned for captions, and Apple's repositories don't have it. The closest one, [apple/FastVLM-0.5B-fp16](https://huggingface.co/apple/FastVLM-0.5B-fp16) (`d241b8ae8acc23e319d79b1022fcba6a967046a3`, 1.8 GB), has the same format and the app can read it, but it gave different captions on 24 test files (39 frames).

## Inside the app

The Core ML weights (`*.mlpackage`) are in this repository, with the license text next to them (`LICENSE-DepthAnything.txt`, `LICENSE-D-FINE.txt`). If a model file is missing, the build stops with an error. To restore it, run `git checkout -- <path>`. To check it, compare the SHA-256 of `weight.bin`.

| Path in MyApp/Resources | Size | SHA-256 of weight.bin | Source | Version | License |
|---|---|---|---|---|---|
| DepthAnything/DepthAnythingV2SmallF16.mlpackage | 48 MB | `fa60d9b6a155734f59029ebb882fd54e549bfaee3539c1a9cbd2cbbab64a0fed` | [apple/coreml-depth-anything-v2-small](https://huggingface.co/apple/coreml-depth-anything-v2-small), same weights | `cfef6f6f2a70783dedc0bfae40cecbc2052285d3` | Apache 2.0 |
| DFINE/dfine_n_coco.mlpackage | 15 MB | `de251abde7a42a7c166b83ad7487a101d5b757149e7162c4cdd1bbc28cf4915b` | [D-FINE](https://github.com/Peterande/D-FINE), `dfine_n_coco.pth` from release dfinev1.0 (SHA-256 `41973938d2784d38a9836990d805b8392855ebf611aba55f0f7add90e110744c`), converted to Core ML for Aftermovie. 45 of the 116 large tensors match byte for byte; the others were merged during conversion | dfinev1.0 | Apache 2.0 |

Apache 2.0 allows both to be shared with the app. The license text, the authors and the note that D-FINE was changed (converted) are in `MyApp/Resources/Licenses.txt`, and the app shows them in **Aftermovie → Licenses**.

## MobileCLIP S2 and FastVLM

These two are not in this repository or in the app: the app downloads them from Hugging Face. Both are under the Apple Machine Learning Research Model license, which allows only non-commercial research. Its "Research Purposes" exclude product development and use in a commercial product.

The page of `apple/coreml-mobileclip` calls the MobileCLIP license `apple-ascl` and points to `LICENSE_weights_data`, but Apple's repository no longer has that file. The `LICENSE_MODELS` that is there now is the research license, the same as for `apple/MobileCLIP-S2`.
