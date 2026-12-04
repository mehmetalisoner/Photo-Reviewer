#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void *pr_open(const char *directory, int gpu_text_only, char *error, int capacity);
void pr_close(void *handle);
// pixels are normalized RGB in planar CHW order, 224 by 224. Output is 768 floats.
int pr_image(void *handle, float *pixels, float *output, char *error, int capacity);
int pr_text(void *handle, const char *text, float *output, char *error, int capacity);
#ifdef __cplusplus
}
#endif
