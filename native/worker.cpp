#include "ocr_engine.h"
#include "json/json.hpp"
#include "plog/Init.h"
#include "plog/Severity.h"

#include <opencv2/imgcodecs.hpp>
#include <opencv2/core.hpp>
#include <opencv2/core/utility.hpp>

#include <algorithm>
#include <cstdint>
#include <cmath>
#include <iostream>
#include <limits>
#include <string>
#include <vector>

using nlohmann::json;

static json make_error(const std::string &message)
{
    return json{{"error", message}};
}

int main(int argc, char **argv)
{
    // Suppress upstream diagnostics on stdout: stdout is the Go worker protocol.
    plog::init(plog::none);
    // OpenCV has its own thread pool; ncnn owns inference parallelism.
    cv::setNumThreads(1);
    if (argc < 2)
    {
        std::cerr << "usage: gouiaocr-ncnn-worker <config.json>\n";
        return 2;
    }

    OCR::OCREngine engine;
    if (!engine.Initialize(argv[1]))
    {
        std::cout << json{{"ready", false}, {"error", "ncnn model initialization failed"}}.dump() << std::endl;
        return 3;
    }

    // stdout is a strict JSON-lines protocol. Diagnostics belong on stderr only.
    std::cout << json{{"ready", true}, {"backend", "ncnn"}, {"model", "PP-OCRv6-Tiny"}}.dump() << std::endl;

    std::string header;
    while (std::getline(std::cin, header))
    {
        if (header.empty()) continue;

        json request;
        try
        {
            request = json::parse(header);
        }
        catch (const std::exception &e)
        {
            std::cout << make_error(std::string("invalid request header: ") + e.what()).dump() << std::endl;
            continue;
        }

        const std::string command = request.value("cmd", std::string("ocr"));
        if (command == "quit")
        {
            std::cout << json{{"ok", true}}.dump() << std::endl;
            break;
        }

        const std::uint64_t image_size = request.value("size", std::uint64_t{0});
        if (image_size == 0 || image_size > (64ULL << 20))
        {
            std::cout << make_error("invalid image size (max 64 MiB)").dump() << std::endl;
            continue;
        }

        std::vector<unsigned char> bytes(static_cast<size_t>(image_size));
        std::cin.read(reinterpret_cast<char *>(bytes.data()), static_cast<std::streamsize>(bytes.size()));
        if (static_cast<size_t>(std::cin.gcount()) != bytes.size())
            break;

        char delimiter = 0;
        if (!std::cin.get(delimiter) || delimiter != '\n')
            break;

        const int source_width = request.value("width", 0);
        const int source_height = request.value("height", 0);
        const std::string source_format = request.value("format", std::string());

        // JPEG's reduced decoder downsamples during decompression, avoiding a
        // full-resolution BGR allocation on large screenshots. The detector
        // still receives at least its 512px working resolution for these sizes.
        int decode_flags = cv::IMREAD_COLOR | cv::IMREAD_IGNORE_ORIENTATION;
        const int source_max_side = std::max(source_width, source_height);
        if (source_format == "jpeg" || source_format == "jpg")
        {
            if (source_max_side >= 2048)
                decode_flags = cv::IMREAD_REDUCED_COLOR_4 | cv::IMREAD_IGNORE_ORIENTATION;
            else if (source_max_side >= 1024)
                decode_flags = cv::IMREAD_REDUCED_COLOR_2 | cv::IMREAD_IGNORE_ORIENTATION;
        }
        cv::Mat image = cv::imdecode(bytes, decode_flags);
        // GOUIAOCR_RELEASE_COMPRESSED_INPUT: retain only decoded pixels during inference.
        std::vector<unsigned char>().swap(bytes);
        if (image.empty())
        {
            std::cout << make_error("OpenCV cannot decode image").dump() << std::endl;
            continue;
        }

        const double scale_x = source_width > 0 ? static_cast<double>(source_width) / image.cols : 1.0;
        const double scale_y = source_height > 0 ? static_cast<double>(source_height) / image.rows : 1.0;

        try
        {
            const auto results = engine.Run(image);
            image.release(); // results retain text/coordinates, not image pixels
            json response;
            response["lines"] = json::array();
            response["regions"] = json::array();
            // Build text in a native std::string. nlohmann::json::operator+=
            // appends array elements; it is not string concatenation.
            std::string all_text;
            bool first = true;
            for (const auto &item : results)
            {
                if (item.line.text.empty()) continue;

                float confidence = item.box.score;
                if (!item.line.scores.empty())
                {
                    float total = 0.0f;
                    for (float score : item.line.scores) total += score;
                    confidence = total / static_cast<float>(item.line.scores.size());
                }
                confidence = std::clamp(confidence * 100.0f, 0.0f, 100.0f);

                int min_x = std::numeric_limits<int>::max();
                int min_y = std::numeric_limits<int>::max();
                int max_x = 0;
                int max_y = 0;
                json points = json::array();
                for (const auto &point : item.box.points)
                {
                    const int px = static_cast<int>(std::lround(point.x * scale_x));
                    const int py = static_cast<int>(std::lround(point.y * scale_y));
                    min_x = std::min(min_x, px);
                    min_y = std::min(min_y, py);
                    max_x = std::max(max_x, px);
                    max_y = std::max(max_y, py);
                    points.push_back({{"x", px}, {"y", py}});
                }
                if (item.box.points.empty())
                {
                    min_x = min_y = max_x = max_y = 0;
                }

                const double center_x = (static_cast<double>(min_x) + max_x) / 2.0;
                const double center_y = (static_cast<double>(min_y) + max_y) / 2.0;
                const json box = json::array({min_x, min_y, max_x, max_y});

                response["lines"].push_back({
                    {"text", item.line.text}, {"confidence", confidence},
                    {"points", points}, {"box", box},
                    {"centerX", center_x}, {"centerY", center_y}
                });
                response["regions"].push_back({
                    {"text", item.line.text}, {"centerX", center_x},
                    {"centerY", center_y}, {"accuracy", confidence}, {"box", box}
                });

                if (!first)
                    all_text.push_back('\n');
                all_text.append(item.line.text);
                first = false;
            }
            response["text"] = all_text;
            response["allText"] = all_text;
            std::cout << response.dump() << std::endl;
        }
        catch (const std::exception &e)
        {
            std::cout << make_error(std::string("inference failed: ") + e.what()).dump() << std::endl;
        }
    }

    return 0;
}
