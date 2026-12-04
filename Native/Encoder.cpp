#include "Encoder.h"
#include "onnxruntime_cxx_api.h"
#include "sentencepiece_processor.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
struct Encoder {
    Ort::Env env{ORT_LOGGING_LEVEL_ERROR, "PhotoReview"};
    Ort::SessionOptions options;
    Ort::Session text{nullptr}, image{nullptr};
    sentencepiece::SentencePieceProcessor tokenizer;
    Ort::MemoryInfo cpu = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
    explicit Encoder(const std::string &dir, bool gpuTextOnly) {
        options.SetIntraOpNumThreads(4);
        options.SetInterOpNumThreads(1);
        options.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
        text = Ort::Session(env, (dir + (gpuTextOnly ? "/text384.onnx" : "/text.onnx")).c_str(), options);
        if (!gpuTextOnly) image = Ort::Session(env, (dir + "/vision.onnx").c_str(), options);
        auto status = tokenizer.Load(dir + "/tokenizer.model");
        if (!status.ok()) throw std::runtime_error(status.ToString());
    }
    void run(Ort::Session &session, const char *input, Ort::Value tensor, float *out) {
        Ort::AllocatorWithDefaultOptions allocator;
        // The paired exports expose a pooled feature vector alongside any token-level features.
        std::string pooled;
        for (size_t i = 0; i < session.GetOutputCount(); ++i) {
            auto shape = session.GetOutputTypeInfo(i).GetTensorTypeAndShapeInfo().GetShape();
            if (shape.size() == 2 && (shape.back() == 768 || shape.back() < 0)) {
                pooled = session.GetOutputNameAllocated(i, allocator).get();
                break;
            }
        }
        if (pooled.empty()) throw std::runtime_error("Encoder has no pooled output.");
        const char *name = pooled.c_str();
        auto values = session.Run(Ort::RunOptions{nullptr}, &input, &tensor, 1, &name, 1);
        if (values[0].GetTensorTypeAndShapeInfo().GetElementCount() != 768)
            throw std::runtime_error("Unexpected embedding dimension.");
        const float *v = values[0].GetTensorData<float>();
        double squared = 0;
        for (int i = 0; i < 768; ++i) squared += v[i] * v[i];
        if (!std::isfinite(squared) || squared < 1e-12) throw std::runtime_error("Invalid embedding.");
        const float scale = 1.0 / std::sqrt(squared);
        for (int i = 0; i < 768; ++i) out[i] = v[i] * scale;
    }
};
}
void *pr_open(const char *dir, int gpu_text_only, char *error, int size) {
    try { return new Encoder(dir, gpu_text_only != 0); }
    catch (const std::exception &e) { std::snprintf(error,size,"%s",e.what()); return nullptr; }
}
void pr_close(void *handle) { delete static_cast<Encoder *>(handle); }
int pr_image(void *handle, float *pixels, float *output, char *error, int size) {
    try {
        auto &e = *static_cast<Encoder *>(handle);
        if (!e.image) throw std::runtime_error("Text-only encoder.");
        std::array<int64_t,4> shape{1,3,224,224};
        e.run(e.image,"pixel_values",Ort::Value::CreateTensor<float>(e.cpu,pixels,3*224*224,shape.data(),4),output);
        return 1;
    } catch (const std::exception &e) { std::snprintf(error,size,"%s",e.what()); return 0; }
}
int pr_text(void *handle, const char *phrase, float *output, char *error, int size) {
    try {
        auto &e = *static_cast<Encoder *>(handle);
        auto ids = e.tokenizer.EncodeAsIds(phrase);
        std::array<int64_t,64> tokens;
        tokens.fill(e.tokenizer.pad_id());
        size_t count = std::min(ids.size(), tokens.size()-1);
        std::copy_n(ids.begin(),count,tokens.begin());
        tokens[count] = e.tokenizer.eos_id();
        std::array<int64_t,2> shape{1,64};
        e.run(e.text,"input_ids",Ort::Value::CreateTensor<int64_t>(e.cpu,tokens.data(),64,shape.data(),2),output);
        return 1;
    } catch (const std::exception &e) { std::snprintf(error,size,"%s",e.what()); return 0; }
}
