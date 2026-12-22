#include "cfc_bridge.h"
#include <opencv2/opencv.hpp>
#include <cstdio>
#include <cstring>
#include <vector>
#include <string>
#include <filesystem>
#include <thread>
#include <chrono>
#include <algorithm>
#include <fstream>

int main() {
    std::vector<std::string> files;
    for (auto& e : std::filesystem::directory_iterator("/tmp/cfcframes"))
        if (e.path().extension() == ".png") files.push_back(e.path());
    std::sort(files.begin(), files.end());
    printf("frames: %zu\n", files.size());
    std::vector<cv::Mat> bgra;
    for (auto& f : files) {
        cv::Mat im = cv::imread(f, cv::IMREAD_UNCHANGED);
        cv::Mat b; cv::cvtColor(im, b, cv::COLOR_RGBA2BGRA);
        bgra.push_back(b);
    }
    const char* dir = "/tmp/cfc_out";
    for (int round = 0; round < 12; ++round) {
        for (size_t i = 0; i < bgra.size(); ++i) {
            auto& m = bgra[i];
            char completed[1024]; int detected = 0, status = 0;
            double prog[32]; int pc = 32;
            int r = cfc_process_bgra(m.data, m.cols, m.rows, (int)m.step, dir, 0,
                                     completed, sizeof(completed), &detected, &status, prog, &pc);
            if (r == 1) {
                printf("COMPLETED '%s' detected=%d at round %d frame %zu\n", completed, detected, round, i);
                std::string p = std::string(dir) + "/" + completed;
                std::ifstream in(p, std::ios::binary);
                std::vector<char> data((std::istreambuf_iterator<char>(in)), {});
                std::ifstream orig("/tmp/cfc_payload.bin", std::ios::binary);
                std::vector<char> expect((std::istreambuf_iterator<char>(orig)), {});
                printf("size=%zu expected=%zu match=%s\n", data.size(), expect.size(), (data == expect) ? "YES" : "NO");
                cfc_shutdown();
                return (data == expect) ? 0 : 2;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
    }
    printf("NOT COMPLETED\n");
    cfc_shutdown();
    return 1;
}
