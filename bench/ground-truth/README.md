# Ground truth files

Put one UTF-8 `.txt` file here for each test image. For `gt_9908.jpg`, use `gt_9908.txt`. Include the human-verified text in reading order. `make bench-single IMAGE=bench/images/gt_9908.jpg` will auto-detect this file, or pass `TRUTH=...` explicitly.
