// exp20：2 路组相联数据 Cache
//   - 256 组（index 8 位），每行 16 Byte（4 个 32 位字，offset 4 位）
//   - tag 20 位；物理地址 = {tag[19:0], index[7:0], offset[3:0]}
//   - 写回（write-back）+ 写分配（write-allocate）
//   - 支持字节写掩码 wstrb
//   - 缺行时向下级存储器整行回填（4 拍，ret_last 表示最后一拍）
//   - 替换脏行时先把整行 128 位写回
//   - 替换策略：优先使用无效路，否则 1 位轮转（近似 LRU）
//
// CPU 侧握手：valid 保持到 addr_ok；addr_ok 后请求被锁存，处理完成后
// 拉高一个周期的 data_ok，读请求同时给出 rdata。
module cache(
    input  wire         clk,
    input  wire         resetn,

    // ---------------- CPU 侧请求 ----------------
    input  wire         valid,      // 本拍有访存请求
    input  wire         op,         // 1: 写，0: 读
    input  wire [  7:0] index,      // 组索引
    input  wire [ 19:0] tag,        // 虚拟/物理 tag
    input  wire [  3:0] offset,     // 行内偏移（字地址，低 2 位为 0）
    input  wire [  3:0] wstrb,      // 字节写使能
    input  wire [ 31:0] wdata,      // 写数据
    output wire         addr_ok,    // 接收本拍请求
    output reg          data_ok,    // 本请求处理完成（单拍脉冲）
    output reg  [ 31:0] rdata,      // 读数据（与 data_ok 同拍有效）

    // ---------------- 下级存储器读接口 ----------------
    output wire         rd_req,     // 发起整行读请求
    output wire [  2:0] rd_type,    // 访问宽度（字：3'b010）
    output wire [ 31:0] rd_addr,    // 读地址（行首地址）
    input  wire         rd_rdy,     // 下级可接收读请求
    input  wire         ret_valid,  // 返回的一个 32 位数据有效
    input  wire         ret_last,   // 返回的是行内最后一个字
    input  wire [ 31:0] ret_data,   // 返回数据

    // ---------------- 下级存储器写接口 ----------------
    output wire         wr_req,     // 发起整行写回
    output wire [  2:0] wr_type,    // 访问宽度
    output wire [ 31:0] wr_addr,    // 写回地址（被替换行的行首地址）
    output wire [  3:0] wr_wstrb,   // 整行写，4 字节全有效
    output wire [127:0] wr_data,    // 整行 128 位写回数据
    input  wire         wr_rdy      // 下级可接收写请求
);

localparam WAYS = 2;

// 行号 = {index[7:0], way}
localparam LINE_NUM = 256 * WAYS;

localparam S_IDLE   = 3'd0,   // 等待新请求
           S_LOOKUP = 3'd1,   // 查表：命中则完成，缺失则选替换路
           S_WB     = 3'd2,   // 脏行写回
           S_RF_REQ = 3'd3,   // 发起整行读请求
           S_RF_DAT = 3'd4;   // 接收 4 拍回填数据并完成原请求

reg [2:0] state;

// ---------------- Cache 存储体 ----------------
reg [127:0] data_mem  [0:LINE_NUM-1];
reg [ 19:0] tag_mem   [0:LINE_NUM-1];
reg        valid_mem  [0:LINE_NUM-1];
reg        dirty_mem  [0:LINE_NUM-1];
reg        lru        [0:255];        // 每组 1 位轮转指针

// ---------------- 请求锁存 ----------------
reg        op_r;
reg [ 7:0] index_r;
reg [19:0] tag_r;
reg [ 3:0] offset_r;
reg [ 3:0] wstrb_r;
reg [31:0] wdata_r;

// ---------------- 回填 / 替换 ----------------
reg [ 1:0] beat_r;       // 回填拍计数 0~3
reg [127:0] line_buf;    // 回填数据缓存
reg        way_r;        // 本次替换的目标路

// ---------------- 两路内容（组合读） ----------------
wire [127:0] line0 = data_mem[{index_r, 1'b0}];
wire [127:0] line1 = data_mem[{index_r, 1'b1}];
wire [ 19:0] tag0  = tag_mem [{index_r, 1'b0}];
wire [ 19:0] tag1  = tag_mem [{index_r, 1'b1}];
wire         v0    = valid_mem[{index_r, 1'b0}];
wire         v1    = valid_mem[{index_r, 1'b1}];

wire hit0 = v0 && (tag0 == tag_r);
wire hit1 = v1 && (tag1 == tag_r);
wire hit  = hit0 || hit1;
wire hit_way = hit0 ? 1'b0 : 1'b1;          // 两路同时命中时优先 0 路
wire [127:0] hit_line = hit0 ? line0 : line1;

// ---------------- 替换路选择 ----------------
reg victim_way;
always @(*) begin
    if (!v0)              victim_way = 1'b0;  // 优先无效路
    else if (!v1)         victim_way = 1'b1;
    else                  victim_way = lru[index_r];
end

wire [127:0] victim_line  = data_mem [{index_r, way_r}];
wire [ 19:0] victim_tag   = tag_mem  [{index_r, way_r}];
wire         victim_valid = valid_mem[{index_r, way_r}];
wire         victim_dirty = dirty_mem[{index_r, way_r}];

// 当前组合选出的替换路状态（用于 S_LOOKUP 决策，此时 way_r 尚未更新）
wire         sel_victim_valid = valid_mem[{index_r, victim_way}];
wire         sel_victim_dirty = dirty_mem[{index_r, victim_way}];

// ---------------- 字选择 / 字节合并 ----------------
// 从 128 位行中选出 offset[3:2] 指定的 32 位字
function [31:0] sel_word;
    input [127:0] line;
    input [  1:0] wsel;
    begin
        case (wsel)
            2'd0:    sel_word = line[ 31:  0];
            2'd1:    sel_word = line[ 63: 32];
            2'd2:    sel_word = line[ 95: 64];
            default: sel_word = line[127: 96];
        endcase
    end
endfunction

// 按 wstrb 把 wdata 合并进指定字
function [127:0] merge_word;
    input [127:0] line;
    input [  1:0] wsel;
    input [ 31:0] wd;
    input [  3:0] stb;
    integer b;
    begin
        merge_word = line;
        for (b = 0; b < 4; b = b + 1)
            if (stb[b])
                merge_word[wsel*32 + b*8 +: 8] = wd[b*8 +: 8];
    end
endfunction

// 回填最后一拍时，把当前返回字拼进整行
wire [127:0] line_full =
    (beat_r == 2'd0) ? {line_buf[127: 32], ret_data} :
    (beat_r == 2'd1) ? {line_buf[127: 64], ret_data, line_buf[ 31:  0]} :
    (beat_r == 2'd2) ? {line_buf[127: 96], ret_data, line_buf[ 63:  0]} :
                       {ret_data,                       line_buf[ 95:  0]};

// ---------------- 对外输出 ----------------
assign addr_ok  = (state == S_IDLE) && valid;

assign rd_req   = (state == S_RF_REQ);
assign rd_type  = 3'b010;
assign rd_addr  = {tag_r, index_r, 4'b0000};

assign wr_req   = (state == S_WB);
assign wr_type  = 3'b010;
assign wr_addr  = {victim_tag, index_r, 4'b0000};
assign wr_wstrb = 4'b1111;
assign wr_data  = victim_line;

// ---------------- 主状态机 ----------------
integer i;
always @(posedge clk) begin
    if (!resetn) begin
        state   <= S_IDLE;
        data_ok <= 1'b0;
        rdata   <= 32'b0;

        op_r    <= 1'b0;
        index_r <= 8'b0;
        tag_r   <= 20'b0;
        offset_r<= 4'b0;
        wstrb_r <= 4'b0;
        wdata_r <= 32'b0;

        beat_r   <= 2'b0;
        line_buf <= 128'b0;
        way_r    <= 1'b0;

        for (i = 0; i < LINE_NUM; i = i + 1) begin
            valid_mem[i] <= 1'b0;
            dirty_mem[i] <= 1'b0;
            tag_mem[i]   <= 20'b0;
        end
        for (i = 0; i < 256; i = i + 1)
            lru[i] <= 1'b0;
    end
    else begin
        data_ok <= 1'b0;      // 默认单拍脉冲

        case (state)
        // ---------------- 接收请求 ----------------
        S_IDLE: begin
            if (valid) begin
                op_r     <= op;
                index_r  <= index;
                tag_r    <= tag;
                offset_r <= offset;
                wstrb_r  <= wstrb;
                wdata_r  <= wdata;
                state    <= S_LOOKUP;
            end
        end

        // ---------------- 查表 ----------------
        S_LOOKUP: begin
            if (hit) begin
                if (op_r) begin
                    // 写命中：按字节掩码更新，置脏
                    data_mem [{index_r, hit_way}] <=
                        merge_word(hit_line, offset_r[3:2], wdata_r, wstrb_r);
                    dirty_mem[{index_r, hit_way}] <= 1'b1;
                end
                else begin
                    // 读命中：返回对应字
                    rdata <= sel_word(hit_line, offset_r[3:2]);
                end
                data_ok <= 1'b1;
                state   <= S_IDLE;
            end
            else begin
                // 缺失：先选替换路
                way_r <= victim_way;
                if (sel_victim_valid && sel_victim_dirty)
                    state <= S_WB;      // 脏行先写回
                else
                    state <= S_RF_REQ;  // 干净/无效，直接回填
            end
        end

        // ---------------- 脏行写回 ----------------
        S_WB: begin
            if (wr_rdy) begin
                state <= S_RF_REQ;
            end
        end

        // ---------------- 发起整行读 ----------------
        S_RF_REQ: begin
            if (rd_rdy) begin
                beat_r   <= 2'b0;
                line_buf <= 128'b0;
                state    <= S_RF_DAT;
            end
        end

        // ---------------- 接收回填 ----------------
        S_RF_DAT: begin
            if (ret_valid) begin
                line_buf[beat_r*32 +: 32] <= ret_data;
                if (beat_r == 2'd3 || ret_last) begin
                    // 整行到齐：写入目标路，完成原请求
                    data_mem [{index_r, way_r}] <=
                        op_r ? merge_word(line_full, offset_r[3:2], wdata_r, wstrb_r)
                             : line_full;
                    tag_mem  [{index_r, way_r}] <= tag_r;
                    valid_mem[{index_r, way_r}] <= 1'b1;
                    dirty_mem[{index_r, way_r}] <= op_r;
                    lru[index_r] <= ~way_r;      // 轮转指针指向另一路

                    if (!op_r)
                        rdata <= sel_word(line_full, offset_r[3:2]);
                    data_ok <= 1'b1;
                    state   <= S_IDLE;
                end
                else begin
                    beat_r <= beat_r + 1'b1;
                end
            end
        end

        default: state <= S_IDLE;
        endcase
    end
end

endmodule
