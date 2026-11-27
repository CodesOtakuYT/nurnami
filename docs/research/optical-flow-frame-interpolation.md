# Optical flow and frame interpolation research: findings for an RTX 3050 Vulkan runtime (as of 2026-11-27)

I kept the research short: 7 web searches or fetches. Each item below is marked **[V]** if I checked it in a primary or near-primary source this session. **[I]** marks my own inference or something recalled from memory that I did not re-check. **[U]** marks something I tried to verify and could not.

## 1. NVIDIA Optical Flow Accelerator (OFA) and VK_NV_optical_flow
- **[V] Grid sizes:** Ampere supports 4x4, 2x2 and 1x1 output grids (Turing supports only 4x4). Ampere also supports external hints, a hardware cost output and ROI flow. The size of the flow and cost images is the session size divided by the grid size. [App note](https://docs.nvidia.com/video-technologies/optical-flow-sdk/nvofa-application-note), [VkOpticalFlowSessionCreateInfoNV](https://registry.khronos.org/vulkan/specs/1.3-extensions/man/html/VkOpticalFlowSessionCreateInfoNV.html)
- **[V] Vulkan support:** OF SDK 5.0 adds Vulkan for Ampere and newer, on Linux and Windows but not WSL. It needs Linux driver 525.85.05 or later and Vulkan 1.3. [SDK docs](https://docs.nvidia.com/video-technologies/optical-flow-sdk/nvofa-programming-guide/index.html), [blog](https://developer.nvidia.com/blog/accelerated-motion-processing-brought-to-vulkan-with-optical-flow-sdk/)
- **[V] Throughput on Ampere:** measured on an RTX 3090, 1080p, optical-flow mode.

  | Grid | SLOW | MEDIUM | FAST |
  |---|---|---|---|
  | 4x4 | 200 fps | 405 fps | 613 fps |
  | 2x2 | ~94 fps | ~154 fps | ~261 fps |
  | 1x1 | ~29 fps | ~45 fps | ~85 fps |

  The 2x2 and 1x1 rows came from a garbled table, so check them against the PDF. On KITTI-2015 at 4x4, the share of bad pixels across the whole image ranges from 18.65% (SLOW) to 25.44% (FAST) in non-occluded areas. That is coarse, block-quality flow. [App note](https://docs.nvidia.com/video-technologies/optical-flow-sdk/nvofa-application-note)
  - **[I] RTX 3050 estimate:** GA107 has a single OFA, likely clocked lower than the 3090's. Expect about 1.3–2.5 ms per 1080p flow at 4x4 MEDIUM/FAST, and about 4× that at 4K. You need two flow passes per interpolated frame (forward and backward). Measure this; I found no published 3050 number.
- **[V] How NVIDIA's FRUC library works:**
  1. NVOFA computes forward and backward flow between the previous and current frame.
  2. A forward-backward consistency check rejects bad vectors.
  3. The rejected vectors are infilled to give dense flow.
  4. The library warps the frames to build the middle frame.
  5. Holes are filled in the image domain.
  6. If a quality threshold fails, it returns the previous frame and sets `bHasFrameRepetitionOccurred`.

  The FRUC APIs are **DX11 and CUDA only**. On Linux, `libNvFRUC.so` needs driver 510.47.03 or later. Inputs are NV12 or ARGB. FRUC takes about 9.23 ms per frame on an RTX 3090 Ti (resolution not stated). [FRUC guide](https://docs.nvidia.com/video-technologies/optical-flow-sdk/nvfruc-programming-guide/index.html), [app note](https://docs.nvidia.com/video-technologies/optical-flow-sdk/nvofa-application-note)
  - **[I] FRUC in this project:** FRUC is a closed binary with no Vulkan entry point. Using it means Vulkan↔CUDA external-memory interop and a CUDA dependency, which conflicts with your no-fallbacks, minimal-deps rules. Treat it as a reference design and reimplement its pipeline in compute shaders on top of VK_NV_optical_flow.
  - **[U] FRUC license:** I did not read the license text. The page only links a "DesignWorks SDK License".
- **[V] DLSS 4 moved off the OFA:** DLSS 4 frame generation replaced hardware optical flow with "a very efficient AI model". NVIDIA says it is 40% faster and uses 30% less VRAM than before, and it can produce up to 3 frames per rendered frame. [NVIDIA](https://www.nvidia.com/en-us/geforce/news/dlss4-multi-frame-generation-ai-innovations), [NVIDIA research](https://research.nvidia.com/labs/adlr/DLSS4)
  - **[I] What that means for Ampere:** NVIDIA has said the OFA was hard to improve, so it is a stagnant path. It is still the cheapest dense-ish motion source on the 3050 because it runs off the SMs. DLSS FG itself does not ship for Ampere, and it is game-only anyway because it needs engine motion vectors and depth.

## 2. Classical motion-compensated frame interpolation (MCFI)
- **[I, from memory, not re-verified this session]:**
  - **TVs** use hierarchical block matching (8x8 or 16x16 blocks, 3D recursive search) and median or vector smoothing. They warp from both sides and pick the source per pixel based on occlusion. Halos around moving objects are the classic artifact.
  - **SVP** is MVTools-based block matching on the GPU, with adaptive artifact masking. It falls back to blending when it lacks confidence. It costs a few ms at 1080p.
  - **mpv `interpolation`** is not motion-compensated. It blends or resamples frames in time to fit the display rate, so it fixes judder cadence but adds no new motion.
  - **FFmpeg `minterpolate`** (`mi_mode=mci`, `me=epzs`/`umh`, `mc_mode=aobmc`) is CPU-only and far from real-time at 1080p.
- **[V] FidelityFX Optical Flow** is a modern compute-shader version of the same family. Its steps are:
  1. Build a luminance pyramid of 6 downscaled levels with SPD (Single Pass Downsampler), plus scene-change detection.
  2. At each level, match 8x8 blocks over a 24x24 search area (256 candidates) using luma SAD.
  3. Refine coarse to fine.
  4. Remove outliers with a 3x3 median filter.

  It is derived from AMD Fluid Motion Frames (FMF) and was ported from OpenCL to HLSL. [GPUOpen OF manual](https://gpuopen.com/manuals/fidelityfx_sdk/techniques/optical-flow/), [GDC2024 Snowdrop deck](https://GPUOpen.com/gdc-presentations/2024/GDC2024_High_Performance_Rendering_in_Snowdrop_Using_AMD_FidelityFX_Super_Resolution_3.pdf)
- **[I] Handling the main artifacts:**
  - Forward-backward consistency gives an occlusion mask.
  - In occluded regions, take colour only from the side where the pixel is visible.
  - Disocclusions: infill flow from background vectors (choose the smaller-magnitude or farther candidate), not by averaging.
  - Low confidence (high OFA cost, or a scene cut): fall back gracefully to the nearest frame, never to a blend.
  - Expanding vector-field discontinuities with a min/max filter reduces halos.

## 3. ML-based video frame interpolation (VFI)
- **[V] RIFE availability:** Practical-RIFE ships the official weights, up to v4.25 or later; only 4.25 was confirmed in this session. [HF mirror](https://huggingface.co/mlx-community/RIFE-4.25)
  - **[V] rife-ncnn-vulkan** runs RIFE on plain Vulkan through ncnn, with no CUDA. [nihui](https://github.com/nihui/rife-ncnn-vulkan), [TNTwise fork with newer models](https://github.com/TNTwise/rife-ncnn-vulkan)
  - **[V] SVP's wiki on RIFE:** TensorRT can be up to about 2× faster than ncnn/Vulkan. Real-time 1080p at 48 fps needs roughly an RTX 3070 with ncnn or an RTX 2060 with TensorRT. [SVP wiki](https://svp-team.com/wiki/RIFE_AI_interpolation)
  - **[V, forum-sourced] RTX 3050 number:** about 45.9 fps at 1080p FP16 with RIFE 4.6 on TensorRT (vs-rife). That is about 22 ms per generated frame. I could not trace it to the original source. [SVP forum](https://www.svp-team.com/forum/viewtopic.php?pid=86931)
  - **[I] What RIFE needs to run here:** RIFE 4.x is a small convolutional net, with about 10–20 MB of weights. Its layers are mostly 3x3 convolutions plus PReLU and warps. It maps well onto implicit-GEMM convolution with fp16 cooperative matrices in plain Vulkan compute; ncnn itself uses cooperative matrices on NVIDIA.
- **[V] Newer research (2025–2026):**
  - **RDVFI (ICLR 2026):** one-step diffusion VFI reaching 17 fps at 1024x576, on a high-end GPU. [project page](https://mayongrui.github.io/RDVFI/)
  - **SG-RIFE (Dec 2025):** a RIFE backbone with frozen DINOv3 features, claimed "near real-time". [arXiv 2512.18241](https://arxiv.org/abs/2512.18241v1)
  - **AceVFI survey (rev. March 2026):** covers 250+ papers. [arXiv 2506.01061](https://arxiv.org/html/2506.01061v3)
  - **[U] IFRNet, FILM, EMA-VFI, AMT, VFIMamba, GIMM-VFI:** not re-verified. From memory, they are all much heavier than RIFE and far from real-time at 1080p on a 3050. They are only candidates for offline slow motion. FILM and VFIMamba in particular are slow and memory-heavy.

## 4. Game frame generation that can be ported
- **[V] AMD FidelityFX SDK:**
  - MIT licence.
  - Includes Frame Interpolation 3.1.5 ("multiple sources of motion vector data") and the Optical Flow component.
  - FSR 3.1 supports DX12 and Vulkan.
  - Caution: the SDK 2.0 README lists "Vulkan currently not supported" as a known issue. Use the FSR 3.1.x / SDK 1.1.x tree for Vulkan.

  [GitHub](https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK), [FSR3 page](https://gpuopen.com/fsr3/)
  - **[I] What it takes to port:** the shaders are HLSL. Its interpolation expects game motion vectors and depth. For video you would feed it only its own optical flow (or OFA flow) and leave out the depth-driven parts. Expect real integration work, not a drop-in. The optical flow piece is the most portable part.
- **[U] XeSS-FG and Lossless Scaling LSFG 3:** searches found nothing usable. XeSS-FG is understood to be closed and Intel-centric. LSFG is a closed, Windows DX12, ML-based flow approach. Neither is a source you can use.

## 5. Recommendation (my inference, built on the facts above)

### (a) Real-time interpolation to display rate
1. **Primary: OFA plus your own FRUC-style compute pipeline.**
   - Run VK_NV_optical_flow at 4x4 MEDIUM, forward and backward, on luma.
   - Use the OFA cost output plus a forward-backward check to build occlusion and confidence masks.
   - Infill and smooth the flow in compute.
   - Do bidirectional backward warping to arbitrary time t, with occlusion-aware blending and halo mitigation.
   - Fall back to frame repeat on scene cuts or low confidence.
   - Expected cost: about 3–5 ms per output frame at 1080p and about 10–18 ms at 4K (estimated). Flow is computed once per source frame pair and reused for all t, so 24→144 is cheap.
2. **Alternative or second flow source: port FidelityFX Optical Flow (MIT).** Use it to refine the OFA flow, or as a portable path. It is pure compute, a few ms at 1080p.
3. **Stretch goal: RIFE 4.x on cooperative-matrix fp16 implicit-GEMM conv in Vulkan.** About 20+ ms per frame at 1080p on a 3050 by TensorRT-class estimates. That is only workable for 24/30→60 at 1080p, or at reduced internal scale (RIFE's `scale=0.5`). Not viable for real-time 4K.

### (b) Offline or slow-motion quality
- Use RIFE 4.2x at full scale, run recursively or at arbitrary timestep.
- Heavier models (EMA-VFI, AMT, SG-RIFE, diffusion VFI) are possible offline but would need a PyTorch or ONNX export plus your own Vulkan kernels. The effort is high and VRAM is tight on 6 GB.

### Main risks
- No published OFA timing for GA107, so benchmark it first.
- 4x4 OFA flow is coarse, so thin structures and halos depend on how good your post-processing is.
- Syncing OFA queue submissions with the decode and present timelines.
- Writing a hand-rolled ML conv engine is a large job; ncnn is a reference for it.
- FidelityFX's Vulkan status in SDK 2.0.
- The FRUC license, if you ever link it.
