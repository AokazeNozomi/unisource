package com.aokazenozomi.unisource.tachi;

import com.aokazenozomi.unisource.tachi.FramePayload;

oneway interface ISourceRuntimeReply {
    void onStarted(String error);
    void onFrame(in FramePayload frame);
    void onLog(String line);
    void onExit(int code);
}
