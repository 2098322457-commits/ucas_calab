// 2x1 类 SRAM→AXI 转接桥（取指/访存各用唯一 ID，读写可并发）
//
// 取指槽：只读，使用 ID_INST = 0
// 访存槽：可读可写，使用 ID_DATA = 1
//
// 两个槽各自持有独立的地址/数据/状态上下文，因此可以同时在途：
//   - AR 通道在两个槽之间轮询仲裁，按 ar_state 给不同 ID；
//   - R 通道按 rid 分发，不同 ID 的响应乱序返回也能正确落位；
//   - AW/W/B 只服务访存槽，写事务天然串行。
//
// 同一 ID 同时最多一笔事务，所以同 ID 响应仍保序；
// 不同 ID 的响应允许乱序，靠 rid 区分。
// 类 SRAM 侧：req 保持到 addr_ok；AXI 完成后由对应槽给出单拍 data_ok。
module sram_axi_bridge(
    input  wire        clk,
    input  wire        aresetn,
    //---------------- inst sram (类 SRAM) ----------------
    input  wire        inst_req,
    input  wire        inst_wr,
    input  wire [ 1:0] inst_size,
    input  wire [ 3:0] inst_wstrb,
    input  wire [31:0] inst_addr,
    input  wire [31:0] inst_wdata,
    output wire        inst_addr_ok,
    output wire        inst_data_ok,
    output wire [31:0] inst_rdata,
    //---------------- data sram (类 SRAM) ----------------
    input  wire        data_req,
    input  wire        data_wr,
    input  wire [ 1:0] data_size,
    input  wire [ 3:0] data_wstrb,
    input  wire [31:0] data_addr,
    input  wire [31:0] data_wdata,
    output wire        data_addr_ok,
    output wire        data_data_ok,
    output wire [31:0] data_rdata,
    //---------------- AXI master ----------------
    //ar
    output wire [ 3:0] arid,
    output wire [31:0] araddr,
    output wire        arvalid,
    input  wire        arready,
    //r
    input  wire [ 3:0] rid,
    input  wire [31:0] rdata,
    input  wire [ 1:0] rresp,
    input  wire        rlast,
    input  wire        rvalid,
    output wire        rready,
    //aw
    output wire [ 3:0] awid,
    output wire [31:0] awaddr,
    output wire        awvalid,
    input  wire        awready,
    //w
    output wire [ 3:0] wid,
    output wire [31:0] wdata,
    output wire [ 3:0] wstrb,
    output wire        wlast,
    output wire        wvalid,
    input  wire        wready,
    //b
    input  wire [ 3:0] bid,
    input  wire [ 1:0] bresp,
    input  wire        bvalid,
    output wire        bready
);

// AXI 事务 ID：取指固定 0，取数固定 1
localparam [3:0] ID_INST = 4'd0;
localparam [3:0] ID_DATA = 4'd1;

// 取指槽状态机（只读）
localparam [1:0] I_IDLE = 2'd0;
localparam [1:0] I_AR   = 2'd1;
localparam [1:0] I_R    = 2'd2;
localparam [1:0] I_DONE = 2'd3;

// 访存槽状态机（可读可写）
localparam [2:0] D_IDLE = 3'd0;
localparam [2:0] D_AR   = 3'd1;
localparam [2:0] D_R    = 3'd2;
localparam [2:0] D_AW   = 3'd3;
localparam [2:0] D_B    = 3'd4;
localparam [2:0] D_DONE = 3'd5;

// AR 通道仲裁：空闲 / 正在发取指地址 / 正在发访存地址
localparam [1:0] AR_FREE = 2'd0;
localparam [1:0] AR_I    = 2'd1;
localparam [1:0] AR_D    = 2'd2;

//---------------- 取指槽上下文 ----------------
reg [1:0]  istate;
reg [31:0] iaddr_r;    // 取指地址
reg [31:0] irdata_r;   // 取指返回的指令

//---------------- 访存槽上下文 ----------------
reg [2:0]  dstate;
reg [31:0] daddr_r;    // 访存地址
reg [31:0] dwdata_r;   // 写数据
reg [ 3:0] dwstrb_r;   // 写选通
reg        aw_done;    // 写地址通道完成
reg        w_done;     // 写数据通道完成
reg [31:0] drdata_r;   // 读回的数据

//---------------- AR 通道仲裁 ----------------
reg [1:0]  ar_state;
reg        ar_rr;      // 轮询位：1 表示上一次服务的是取指槽

wire i_want_ar = (istate == I_AR);
wire d_want_ar = (dstate == D_AR);

assign arvalid = ((ar_state == AR_I) & i_want_ar) |
                 ((ar_state == AR_D) & d_want_ar);
assign arid    = (ar_state == AR_I) ? ID_INST : ID_DATA;
assign araddr  = (ar_state == AR_I) ? iaddr_r : daddr_r;

wire ar_hs = arvalid & arready;

//---------------- R 通道按 rid 分发 ----------------
assign rready = (rid == ID_INST) ? (istate == I_R) :
                (rid == ID_DATA) ? (dstate == D_R) : 1'b0;

wire r_hs_i = rvalid & (rid == ID_INST) & (istate == I_R);
wire r_hs_d = rvalid & (rid == ID_DATA) & (dstate == D_R);

//---------------- AW/W/B 只服务访存槽 ----------------
assign awid    = ID_DATA;
assign awaddr  = daddr_r;
assign awvalid = (dstate == D_AW) & ~aw_done;
assign wid     = ID_DATA;
assign wdata   = dwdata_r;
assign wstrb   = dwstrb_r;
assign wlast   = 1'b1;
assign wvalid  = (dstate == D_AW) & ~w_done;
assign bready  = (dstate == D_B);

wire aw_hs = awvalid & awready;
wire w_hs  = wvalid  & wready;
wire aw_done_now = aw_done | aw_hs;
wire w_done_now  = w_done  | w_hs;

//---------------- 类 SRAM 侧握手 ----------------
assign inst_addr_ok = (istate == I_IDLE) & inst_req;
assign data_addr_ok = (dstate == D_IDLE) & data_req;
assign inst_data_ok = (istate == I_DONE);
assign data_data_ok = (dstate == D_DONE);
assign inst_rdata   = irdata_r;
assign data_rdata   = drdata_r;

//---------------- AR 通道轮询仲裁 ----------------
always @(posedge clk) begin
    if (!aresetn) begin
        ar_state <= AR_FREE;
        ar_rr    <= 1'b0;
    end
    else begin
        case (ar_state)
            AR_FREE: begin
                if (i_want_ar && d_want_ar) begin
                    ar_state <= ar_rr ? AR_D : AR_I;
                    ar_rr    <= ~ar_rr;
                end
                else if (i_want_ar) begin
                    ar_state <= AR_I;
                    ar_rr    <= 1'b1;
                end
                else if (d_want_ar) begin
                    ar_state <= AR_D;
                    ar_rr    <= 1'b0;
                end
            end
            AR_I: begin
                if (ar_hs || !i_want_ar) ar_state <= AR_FREE;
            end
            AR_D: begin
                if (ar_hs || !d_want_ar) ar_state <= AR_FREE;
            end
            default: ar_state <= AR_FREE;
        endcase
    end
end

//---------------- 取指槽：只读 ----------------
always @(posedge clk) begin
    if (!aresetn) begin
        istate   <= I_IDLE;
        iaddr_r  <= 32'b0;
        irdata_r <= 32'b0;
    end
    else begin
        case (istate)
            I_IDLE: begin
                if (inst_req) begin
                    iaddr_r <= inst_addr;
                    istate  <= I_AR;
                end
            end
            I_AR: begin
                if (ar_hs && (ar_state == AR_I)) istate <= I_R;
            end
            I_R: begin
                if (r_hs_i) begin
                    irdata_r <= rdata;
                    istate   <= I_DONE;
                end
            end
            I_DONE: istate <= I_IDLE;
            default: istate <= I_IDLE;
        endcase
    end
end

//---------------- 访存槽：可读可写 ----------------
always @(posedge clk) begin
    if (!aresetn) begin
        dstate   <= D_IDLE;
        daddr_r  <= 32'b0;
        dwdata_r <= 32'b0;
        dwstrb_r <= 4'b0;
        aw_done  <= 1'b0;
        w_done   <= 1'b0;
        drdata_r <= 32'b0;
    end
    else begin
        case (dstate)
            D_IDLE: begin
                if (data_req) begin
                    daddr_r  <= data_addr;
                    dwdata_r <= data_wdata;
                    dwstrb_r <= data_wstrb;
                    aw_done  <= 1'b0;
                    w_done   <= 1'b0;
                    dstate   <= data_wr ? D_AW : D_AR;
                end
            end
            D_AR: begin
                if (ar_hs && (ar_state == AR_D)) dstate <= D_R;
            end
            D_R: begin
                if (r_hs_d) begin
                    drdata_r <= rdata;
                    dstate   <= D_DONE;
                end
            end
            D_AW: begin
                aw_done <= aw_done_now;
                w_done  <= w_done_now;
                if (aw_done_now && w_done_now) dstate <= D_B;
            end
            D_B: begin
                if (bvalid) dstate <= D_DONE;
            end
            D_DONE: dstate <= D_IDLE;
            default: dstate <= D_IDLE;
        endcase
    end
end

endmodule
