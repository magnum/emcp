# frozen_string_literal: true

class ErrorsController < ApplicationController
  layout "error"

  def show
    @report = Emcp::ErrorReport.new(request)
    render status: @report.status
  end
end
