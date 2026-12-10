# Third-party notices

OpenClicky bundles the skills below for its background jobs. They are off until you turn them on. Each file is an unmodified copy of the upstream file.

## Hermes Agent

From https://github.com/NousResearch/hermes-agent at commit `e6c951e777655d43c590bb0da13aa87fc2275d1a`, under the MIT licence reproduced at the end of this section.

### humanizer

- Upstream: `skills/creative/humanizer`
- Author: Siqi Chen (@blader, https://github.com/blader/humanizer), ported by Hermes Agent
- Licence: MIT, under its own licence file (reproduced below and shipped beside the skill as `LICENSE`) and Hermes Agent's.

```text
MIT License

Copyright (c) 2025 Siqi Chen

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
```

### songwriting-and-ai-music

- Upstream: `skills/creative/songwriting-and-ai-music`
- Author: Teknium (teknium1), Hermes Agent
- Licence: MIT, Hermes Agent's (below).

### document-to-action-items

- Upstream: `skills/productivity/document-to-action-items`
- Author: Ben Barclay (benbarclay), Hermes Agent
- Licence: MIT, Hermes Agent's (below).

### meeting-action-items

- Upstream: `skills/productivity/meeting-action-items`
- Author: Ben Barclay (benbarclay), Hermes Agent
- Licence: MIT, Hermes Agent's (below).

### Hermes Agent licence

The fork notice at its end is about Hermes Agent's Google OAuth client. OpenClicky takes no Google skills and no OAuth client from Hermes Agent.

```text
MIT License

Copyright (c) 2025 Nous Research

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

---

Third-Party Credentials and Fork Notice

Open-source forks and redistributions of Hermes Agent need their own Google
Cloud OAuth client and must not reuse Nous Research's Google Cloud OAuth Client
ID. A fork's or redistribution's own OAuth client will not get Connect with
Gemini access unless it is approved by Google. The MIT License above applies to
the software source code and does not grant permission to reuse Nous Research's
registered client credentials.
```
