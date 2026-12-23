package com.aokazenozomi.unisource.tachi;

import com.aokazenozomi.unisource.tachi.FramePayload;
import com.aokazenozomi.unisource.tachi.ISourceRuntimeReply;

interface ISourceRuntime {
    int[] hello();
    String openWorker(String argsJson, ISourceRuntimeReply replyTo);
    oneway void sendFrame(String sessionToken, in FramePayload frame);
}
