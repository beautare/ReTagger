//
//  AVAudioEngine+OutputDevice.swift
//  ReTagger
//
//  输出设备变化（插拔耳机、切换扬声器）后的通知与重连
//

import AVFoundation
import Combine

extension AVAudioEngine {
    /// 输出设备变化时系统会停掉引擎并发出通知，引擎不会自己恢复。在主线程送达
    var outputDeviceChanges: AnyPublisher<Void, Never> {
        NotificationCenter.default
            .publisher(for: .AVAudioEngineConfigurationChange, object: self)
            .receive(on: DispatchQueue.main)
            .map { _ in }
            .eraseToAnyPublisher()
    }

    /// 按当前输出设备的格式重连混音输出。
    /// 没有任何输出设备时格式的采样率为 0，拿它连接会让应用崩溃，因此等设备回来再连
    func reconnectOutput() {
        let format = outputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        connect(mainMixerNode, to: outputNode, format: format)
    }
}
