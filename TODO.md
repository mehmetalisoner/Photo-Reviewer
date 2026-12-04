# Photo Review backlog

- [ ] **Benchmark RTX 5090 recognition for notes and memes.** Measure the included SSH CUDA worker on representative labeled photos, compare pretrained image/text embeddings and a trained classifier against Apple Vision, and evaluate fine-tuning if the classifier misses recurring cases. Measure precision, recall, transfer time and inference time on held-out photos. Verify the Mac can search cached scores with the worker offline and reindexes only changed images or a changed encoder. See [recognition](Sources/Recognition.swift) and [indexing](Sources/Model.swift).
