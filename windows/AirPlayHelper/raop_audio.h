// RAOP packets belong to their RTP worker. Emit packed stereo at the same
// rate as the Mac adapter so the host needs no protocol-specific decoder.
#include <libavcodec/avcodec.h>
#include <libswresample/swresample.h>

static _Thread_local AVCodecContext *decoder;
static _Thread_local AVFrame *frame;
static _Thread_local SwrContext *mixer;
static _Thread_local unsigned format;

static void disposeAudio(void *ctx) {
    avcodec_free_context(&decoder);
    av_frame_free(&frame);
    swr_free(&mixer);
    format=0;
}
static void audioEnded(void *ctx) {
    disposeAudio(ctx);
    event('B',NULL,0);
}
static bool configureAudio(uint8_t type) {
    if (format == type && decoder) return true;
    disposeAudio(NULL);
    static const uint8_t alac[] = {0,0,0,36,'a','l','a','c',0,0,0,0,0,0,1,96,
        0,16,40,10,14,2,0,255,0,0,0,0,0,0,0,0,0,0,172,68};
    static const uint8_t lc[] = {0x12,0x10}, eld[] = {0xf8,0xe8,0x50,0};
    const uint8_t *cookie;
    int length;
    switch(type) {
        case 2: cookie=alac; length=sizeof alac; break;
        case 4: cookie=lc; length=sizeof lc; break;
        case 8: cookie=eld; length=sizeof eld; break;
        default: return false;
    }
    const AVCodec *codec=avcodec_find_decoder(type==2 ? AV_CODEC_ID_ALAC : AV_CODEC_ID_AAC);
    if (!codec || !(decoder=avcodec_alloc_context3(codec)) || !(frame=av_frame_alloc())) goto fail;
    decoder->extradata=av_mallocz(length+AV_INPUT_BUFFER_PADDING_SIZE);
    if (!decoder->extradata) goto fail;
    memcpy(decoder->extradata, cookie, length);
    decoder->extradata_size=length;
    decoder->sample_rate=44100;
    av_channel_layout_default(&decoder->ch_layout, 2);
    if (avcodec_open2(decoder,codec,NULL)<0) goto fail;
    format=type;
    return true;
fail:
    disposeAudio(NULL);
    return false;
}

static void audio(void *ctx, raop_ntp_t *clock, audio_decode_struct *sample) {
    if (!sample || !sample->data || sample->data_len<=0 || sample->data_len>65536
        || !configureAudio(sample->ct)) return;
    AVPacket *packet=av_packet_alloc();
    if (!packet || av_new_packet(packet,sample->data_len)<0) { av_packet_free(&packet); return; }
    memcpy(packet->data,sample->data,sample->data_len);
    int rc=avcodec_send_packet(decoder,packet);
    av_packet_free(&packet);
    if (rc<0) return;
    while (avcodec_receive_frame(decoder,frame)==0) {
        if (frame->sample_rate!=44100 || frame->ch_layout.nb_channels!=2) return;
        if (!mixer) {
            AVChannelLayout stereo=AV_CHANNEL_LAYOUT_STEREO;
            if (swr_alloc_set_opts2(&mixer,&stereo,AV_SAMPLE_FMT_S16,44100,&frame->ch_layout,
                    frame->format,frame->sample_rate,0,NULL)<0 || swr_init(mixer)<0) {
                disposeAudio(NULL);
                return;
            }
        }
        int16_t pcm[2048*2];
        uint8_t *out=(uint8_t *)pcm;
        int n=swr_convert(mixer,&out,2048,(const uint8_t **)frame->extended_data,frame->nb_samples);
        if (n>0) event('A',pcm,n*4);
    }
}
