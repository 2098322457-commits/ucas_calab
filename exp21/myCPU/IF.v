// IF 阶段：PC 生成与取指。
// exp19 起取指地址需要虚拟→物理翻译（TLB/DMW），为了不让翻译逻辑组合地压进
// 分支目标/总线地址路径，这里把“准备地址”和“发请求”拆成两拍：
//   S_IDLE：用已寄存的 pc 做翻译，锁存 addr_r/pa_r（分支时只寄存目标 pc）；
//   S_REQ ：用锁存的 pa_r 发请求；若该 VA 命中取指页异常，则直接送标记给 ID。
// 其余 S_ADDR/S_DATA/S_HOLD 与旧版语义一致（等地址/等数据/暂存）。
module if_stage(
    input  wire        clk,        // 时钟
    input  wire        reset,      // 同步复位，高有效
    input  wire        stall,      // 流水线暂停（load-use 冲突或乘除多周期时由 ID 拉高）
    input  wire        hold,       // MEM 级访存未完成，冻结前端
    input  wire        br_taken,   // 分支/跳转已判定发生
    input  wire [31:0] br_target,  // 分支/跳转目标地址
    // exp19：虚实地址翻译（翻译逻辑在 ID 中，使用 TLB/CSR；此处只负责使用结果）
    output wire [31:0] if_va,      // 当前要取指的虚拟地址（送 ID 做翻译）
    input  wire [31:0] fetch_pa,   // 该虚拟地址翻译后的物理地址
    input  wire        fetch_exc,  // 该虚拟地址取指页异常（TLBR/PIF/PPI）
    input  wire [ 5:0] fetch_ecode,// 取指页异常编码
    // inst sram interface（类 SRAM 握手）
    output wire        inst_sram_req,   // 取指请求（组合输出）
    output wire        inst_sram_wr,    // 取指固定为读
    output wire [ 1:0] inst_sram_size,  // 取指固定按字
    output wire [ 3:0] inst_sram_wstrb, // 取指无写选通
    output wire [31:0] inst_sram_addr,  // 取指地址（S_IDLE 用 PC，S_ADDR 用锁存值）
    output wire [31:0] inst_sram_wdata, // 取指无写数据
    input  wire        inst_sram_addr_ok, // 地址握手
    input  wire        inst_sram_data_ok, // 数据握手
    input  wire [31:0] inst_sram_rdata,   // 取回指令
    output wire        if_busy,           // 取指请求未完成
    // IF-ID pipeline bus
    output reg         if_id_valid,
    output reg  [31:0] if_id_pc,
    output reg  [31:0] if_id_inst,
    output reg         if_id_fetch_exc,   // 本指令为取指页异常标记（由 ID 按序提交）
    output reg  [ 5:0] if_id_fetch_ecode  // 取指页异常编码
);

localparam S_IDLE = 3'd0;   // 空闲：准备下一次取指（地址翻译/分支重定向）
localparam S_REQ  = 3'd1;   // 发出请求：用锁存的物理地址发起取指
localparam S_ADDR = 3'd2;   // 等地址握手（addr_ok 未在发请求当拍到达）
localparam S_DATA = 3'd3;   // 等数据握手
localparam S_HOLD = 3'd4;   // 已取回但送不进 ID，暂存等待

reg [2:0]  state;
reg [31:0] pc;          // 当前取指 PC（虚拟地址）
reg [31:0] req_pc;      // 当前请求对应的 PC
reg [31:0] addr_r;      // 请求虚拟地址锁存
reg [31:0] pa_r;        // 请求物理地址锁存（发起请求时的翻译结果）
reg [31:0] pend_inst;   // stall/hold 期间暂存的取回指令
reg [31:0] pend_pc;     // 暂存指令对应的 PC
reg        first_fetch; // 复位后第一次取指只用于对齐
reg        pend_fetch_exc;   // 本拍取指 VA 的页异常标志（S_REQ 使用）
reg [ 5:0] pend_fetch_ecode; // 本拍取指页异常编码

assign inst_sram_wr    = 1'b0;
assign inst_sram_size  = 2'b10;
assign inst_sram_wstrb = 4'b0;
assign inst_sram_wdata = 32'b0;

// 当前取指虚拟地址：只用已寄存的 PC，避免分支目标/翻译逻辑组合进请求地址路径
assign if_va = (state == S_IDLE) ? pc : addr_r;

// 请求信号只依赖状态寄存器（S_REQ/S_ADDR），物理地址来自 pa_r 寄存器
assign inst_sram_req  = ((state == S_REQ) || (state == S_ADDR)) && !pend_fetch_exc;
assign inst_sram_addr = pa_r;

// 地址尚未接收、或数据尚未返回时算忙；S_HOLD 不算忙，否则会死锁
// （S_REQ 为发出请求的当拍，与旧版 S_IDLE 发请求的口径一致，不计入 busy）
assign if_busy = (state == S_ADDR) || (state == S_DATA);

always @(posedge clk) begin
    if (reset) begin
        state              <= S_IDLE;
        pc                 <= 32'h1bfffffc;
        req_pc             <= 32'b0;
        addr_r             <= 32'b0;
        pa_r               <= 32'b0;
        pend_inst          <= 32'b0;
        pend_pc            <= 32'b0;
        first_fetch        <= 1'b1;
        if_id_valid        <= 1'b0;
        if_id_pc           <= 32'b0;
        if_id_inst         <= 32'b0;
        if_id_fetch_exc    <= 1'b0;
        if_id_fetch_ecode  <= 6'b0;
    end
    else begin
        case (state)
            S_IDLE: begin
                if (br_taken) begin
                    // 分支/异常/ertn 重定向：先寄存目标 PC，下一拍再翻译并发请求，
                    // 使 br_target/stall 不再组合地进入取指地址路径。
                    if_id_valid      <= 1'b0;      // 旧指令已被 ID 取走
                    if_id_fetch_exc  <= 1'b0;
                    pc               <= br_target;
                end
                else if (!stall && !hold) begin
                    if_id_valid      <= 1'b0;
                    if_id_fetch_exc  <= 1'b0;
                    req_pc           <= pc;
                    addr_r           <= pc;
                    pa_r             <= fetch_pa;   // 由 ID 依据寄存的 pc 翻译得到
                    pend_fetch_exc   <= fetch_exc && !first_fetch;
                    pend_fetch_ecode <= fetch_ecode;
                    state            <= S_REQ;
                end
            end

            S_REQ: begin
                if (pend_fetch_exc) begin
                    // 取指页异常：不发总线请求，直接向 ID 送一条标记（PC 即异常虚拟地址），
                    // 由 ID 在指令按序提交时用现有异常通道抛出 TLBR/PIF/PPI。
                    if_id_valid       <= 1'b1;
                    if_id_pc          <= addr_r;
                    if_id_inst        <= 32'h02800000; // addi.w r0,r0,0（占位）
                    if_id_fetch_exc   <= 1'b1;
                    if_id_fetch_ecode <= pend_fetch_ecode;
                    pc                <= addr_r + 32'h4;
                    state             <= S_IDLE;
                end
                else if (inst_sram_addr_ok) begin
                    state <= S_DATA;
                end
                else begin
                    state <= S_ADDR;
                end
            end

            S_ADDR: begin
                if (inst_sram_addr_ok) state <= S_DATA;
            end

            S_DATA: begin
                if (inst_sram_data_ok) begin
                    if (br_taken) begin
                        if_id_valid <= 1'b0;
                        pc          <= br_target;
                        state       <= S_IDLE;
                    end
                    else if (first_fetch) begin
                        first_fetch <= 1'b0;
                        pc          <= req_pc + 32'h4;
                        state       <= S_IDLE;
                    end
                    else if (stall || hold) begin
                        pend_inst    <= inst_sram_rdata;
                        pend_pc      <= req_pc;
                        if_id_fetch_exc <= 1'b0;
                        state        <= S_HOLD;
                    end
                    else begin
                        if_id_valid       <= 1'b1;
                        if_id_pc          <= req_pc;
                        if_id_inst        <= inst_sram_rdata;
                        if_id_fetch_exc   <= 1'b0;
                        pc                <= req_pc + 32'h4;
                        state             <= S_IDLE;
                    end
                end
            end

            S_HOLD: begin
                if (first_fetch) begin
                    first_fetch <= 1'b0;
                    pc          <= pend_pc + 32'h4;
                    state       <= S_IDLE;
                end
                else if (br_taken) begin
                    if_id_valid <= 1'b0;
                    pc          <= br_target;
                    state       <= S_IDLE;
                end
                else if (!stall && !hold) begin
                    if_id_valid       <= 1'b1;
                    if_id_pc          <= pend_pc;
                    if_id_inst        <= pend_inst;
                    if_id_fetch_exc   <= 1'b0;
                    pc                <= pend_pc + 32'h4;
                    state             <= S_IDLE;
                end
            end

            default: state <= S_IDLE;
        endcase
    end
end

endmodule
