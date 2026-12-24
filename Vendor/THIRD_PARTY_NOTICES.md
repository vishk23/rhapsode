# Third-party notices

## Muesli

The system-audio tap and aggregate device setup in `Sources/Meetings/Capture/CaptureSources.swift`
is adapted from Muesli.

    MIT License

    Copyright (c) 2026 Pranav Hari

    Permission is hereby granted, free of charge, to any person obtaining a copy
    of this software and associated documentation files (the "Software"), to deal
    in the Software without restriction, including without limitation the rights
    to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    copies of the Software, and to permit persons to whom the Software is
    furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all
    copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    SOFTWARE.

## Speaker recognition models

Meeting speaker labels use models downloaded on first use from
https://huggingface.co/FluidInference/speaker-diarization-coreml, licensed under
CC-BY-4.0 (https://creativecommons.org/licenses/by/4.0/). Credit to pyannote
(segmentation), WeSpeaker (speaker embeddings), BUT Speech@FIT (VBx clustering) and
Fluid Inference (Core ML conversion).
