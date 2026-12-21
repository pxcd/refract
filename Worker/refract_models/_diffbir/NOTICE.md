# DiffBIR inference components

Based on XPixelGroup/DiffBIR commit 5c2d6c177c3f2965e6d33a32931248d242ef7b3d, Apache 2.0.
https://github.com/XPixelGroup/DiffBIR/tree/5c2d6c177c3f2965e6d33a32931248d242ef7b3d

Refract ships the SwinIR, ControlLDM, CLIP, VAE and spaced-sampler inference subset.
Refract modifications use bundled configuration, local verified weight loading,
PyTorch tensor operations, torchvision stochastic depth, and worker progress callbacks.
The text encoder omits layers unused by this checkpoint, and this route uses the
untiled VAE. The upstream training, captioning, download and CLI code is excluded.

The SwinIR implementation is attributed in its source header. CLIP sources and the
tokenizer are derived from OpenAI CLIP. See the accompanying license files.
