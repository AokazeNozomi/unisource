package com.aokazenozomi.unisource.tachi;

import com.aokazenozomi.unisource.tachi.FramePayload;
import com.aokazenozomi.unisource.tachi.ISourceRuntimeReply;

interface ISourceRuntime {
    int[] hello();
    oneway void openWorker(String argsJson, ISourceRuntimeReply replyTo);
    oneway void sendFrame(in FramePayload frame);
}
